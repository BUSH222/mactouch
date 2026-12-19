// mactouch.cpp — the live Windows engine: trackpad touch frames -> macOS-feel pointer.
//
// Reads raw 0x31 frames from the mactouchpump2 kernel filter's control device (the filter
// switched the pad into multitouch mode and pumps the reports; the inbox mouse collection
// gets nothing once the mode switch has landed, so there is no double input and no PnP
// disable is needed), decodes them, runs the C++ recognizer (mactouch_recognizer.cpp, a
// verified port of analysis/recognizer.py) and emits pointer / button / wheel input with
// SendInput. Windows' own pointer acceleration is neutralised while it runs and restored
// on exit.
//
//   mactouch run [--no-epp] [--log <file>] [--gain <x>]
//   mactouch replay <frames.tsv> [--speed <x>] [--dry] [--log <file>] [--gain <x>]
//   mactouch selftest <frames.tsv> <expected.csv>     (runs mactouch_recognizer_test.exe)
//   mactouch stop                                     (restore the saved mouse settings)
//
// Stopping: Ctrl-C in the console or `mactouch.exe stop` (signals the running engine); the
// saved mouse settings are restored. Esc does nothing - the engine runs unattended at logon.
//
// Build (x64 Native Tools / MSVC Build Tools):  build_mactouch.bat
//   cl /nologo /O2 /EHsc /std:c++17 /W3 mactouch.cpp mactouch_recognizer.cpp /Fe:mactouch.exe
#include <windows.h>
#include <aclapi.h>
#include <sddl.h>
#include <winternl.h>

#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <mutex>
#include <thread>
#include <vector>

#include "mactouch_recognizer.h"

// ───────────────────────────── control device (the filter) ─────────────────────────────
#define IOCTL_MACTOUCH_GET_STATE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define IOCTL_MACTOUCH_READ_FRAME CTL_CODE(FILE_DEVICE_UNKNOWN, 0x801, METHOD_BUFFERED, FILE_ANY_ACCESS)

struct Diag {
    LONG ModeSwitched, ConfigureAttempts, LastModeSwitchStatus, CntInternal, CntDelivered,
        CntDropped, CntDefault, CntDeviceControl, IoctlCount, IoctlLog[16], DetourResult,
        FwdCount, FwdFailCount, FwdLastStatus, TransportSent, TransportDone, TransportFailed,
        TransportNonTouch, TransportOutstanding, ClientIdFirst4, OldDispatchLow,
        NewDispatchLow, ForwardSendOk, TransportLastStatus, CntRead, ReadFwdStatus;
};

typedef LONG(NTAPI* NtCreateFileFn)(PHANDLE, ACCESS_MASK, POBJECT_ATTRIBUTES, PIO_STATUS_BLOCK,
                                    PLARGE_INTEGER, ULONG, ULONG, ULONG, ULONG, PVOID, ULONG);

static HANDLE open_control_device() {
    HANDLE h = CreateFileW(L"\\\\.\\mactouchpump2", GENERIC_READ | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, 0,
                           nullptr);
    if (h != INVALID_HANDLE_VALUE) return h;
    // The Win32 \\.\ name may not resolve; the NT path always does (same as pump_reader.py).
    HMODULE nt = GetModuleHandleW(L"ntdll.dll");
    auto fn = (NtCreateFileFn)(nt ? GetProcAddress(nt, "NtCreateFile") : nullptr);
    if (!fn) return INVALID_HANDLE_VALUE;
    const wchar_t* name = L"\\??\\mactouchpump2";
    UNICODE_STRING us;
    us.Buffer = (PWSTR)name;
    us.Length = (USHORT)(wcslen(name) * sizeof(wchar_t));
    us.MaximumLength = us.Length + sizeof(wchar_t);
    OBJECT_ATTRIBUTES oa;
    InitializeObjectAttributes(&oa, &us, OBJ_CASE_INSENSITIVE, nullptr, nullptr);
    IO_STATUS_BLOCK iosb;
    HANDLE nh = nullptr;
    LONG st = fn(&nh, GENERIC_READ | GENERIC_WRITE, &oa, &iosb, nullptr, 0,
                 FILE_SHARE_READ | FILE_SHARE_WRITE, FILE_OPEN, 0, nullptr, 0);
    if (st < 0) return INVALID_HANDLE_VALUE;
    return nh;
}

static bool get_diag(HANDLE h, Diag* d) {
    DWORD got = 0;
    return DeviceIoControl(h, IOCTL_MACTOUCH_GET_STATE, nullptr, 0, d, sizeof(*d), &got,
                           nullptr) != 0;
}

// ───────────────────────────── logging ─────────────────────────────
static FILE* g_log = nullptr;

static void log_line(const char* s) {
    if (g_log) {
        fputs(s, g_log);
        fputc('\n', g_log);
        fflush(g_log);
    }
}

// ───────────────────────────── time ─────────────────────────────
static int64_t qpc_ns(int64_t start) {
    static LARGE_INTEGER freq = [] {
        LARGE_INTEGER f;
        QueryPerformanceFrequency(&f);
        return f;
    }();
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    double ns = (double)(c.QuadPart - start) * 1e9 / (double)freq.QuadPart;
    return (int64_t)(ns + 0.5);
}

static int64_t qpc_now() {
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return c.QuadPart;
}

// ───────────────────────────── decoder (0x31 report -> recognizer Frame) ─────────────────────────────
static const double X_MIN = -3678, X_MAX = 3934, X_MM = 160.0;
static const double Y_MIN = -2479, Y_MAX = 2586, Y_MM = 114.9;
static const double X_UPMM = (X_MAX - X_MIN) / X_MM;  // 47.575
static const double Y_UPMM = (Y_MAX - Y_MIN) / Y_MM;  // 44.084

static int s13(int v) {
    v &= 0x1FFF;
    return (v & 0x1000) ? v - 0x2000 : v;
}

struct RawTouch {
    int id = 0, st = 0, x = 0, y = 0, size = 0, press = 0, major = 0, minor = 0, orient = 0;
};
struct RawFrame {
    int rid = 0, clicks = 0, click = 0, ts = 0, n = 0;
    RawTouch t[16];
};

// Decodes one report (0x31 BT / 0x02 USB, 0xF7 double wrapping); returns frames produced.
static int decode_report(const uint8_t* d, int len, RawFrame* out, int maxout) {
    if (len < 1) return 0;
    int rid = d[0];
    if (rid == 0xF7) {
        if (len < 2) return 0;
        int n1 = d[1];
        if (n1 < 0 || 2 + n1 > len) return 0;
        RawFrame a[2], b[2];
        int na = decode_report(d + 2, n1, a, 2);
        int nb = decode_report(d + 2 + n1, len - 2 - n1, b, 2);
        int k = 0;
        for (int i = 0; i < na && k < maxout; i++) out[k++] = a[i];
        for (int i = 0; i < nb && k < maxout; i++) out[k++] = b[i];
        return k;
    }
    int prefix;
    if (rid == 0x31) prefix = 4;
    else if (rid == 0x02) prefix = 12;
    else return 0;
    if (len < prefix || (len - prefix) % 9 != 0) return 0;
    int n = (len - prefix) / 9;
    if (n > 15) return 0;
    RawFrame& f = out[0];
    f.rid = rid;
    uint8_t b1 = d[1];
    f.clicks = b1 & 0x0F;
    f.click = b1 & 0x01;
    f.ts = (b1 >> 6) | (d[2] << 2) | (d[3] << 10);
    f.n = n;
    for (int i = 0; i < n; i++) {
        const uint8_t* t = d + prefix + i * 9;
        int xbits = t[0] | ((t[1] & 0x1F) << 8);
        int ybits = (t[1] >> 5) | (t[2] << 3) | ((t[3] & 0x03) << 11);
        RawTouch& c = f.t[i];
        c.x = s13(xbits);
        c.y = -s13(ybits);
        c.st = t[3] & 0xC0;
        c.major = t[4];
        c.minor = t[5];
        c.size = t[6];
        c.press = t[7];
        c.id = t[8] & 0x0F;
        c.orient = (t[8] >> 5) - 4;
    }
    return 1;
}

static Frame raw_to_frame(const RawFrame& rf, uint64_t t_ns) {
    Frame fr;
    fr.t_ns = t_ns;
    fr.click = rf.click != 0;
    for (int i = 0; i < rf.n; i++) {
        const RawTouch& c = rf.t[i];
        if (c.st != 0x80) continue;  // touching only (recognizer contract)
        Touch tc;
        tc.id = c.id;
        tc.x_mm = (c.x - X_MIN) / X_UPMM;
        // c.y = -s13(ybits) follows Linux hid-magicmouse, whose ABS_MT_POSITION_Y is
        // down-positive (the driver negates the raw Y, which is up-positive like the pointer).
        // The recognizer's y_mm is UP-positive (macOS convention: max y = top of the pad,
        // pointer dy = -g * dy_mm), so negate back here.
        tc.y_mm = (-c.y - Y_MIN) / Y_UPMM;
        fr.touches.push_back(tc);
    }
    return fr;
}

// ───────────────────────────── emitter (SendInput) ─────────────────────────────
struct Emitter {
    bool dry = false;
    double gain_x = 1.0, gain_y = 1.0;  // --gain * resolution scale (x, y separately)
    double acc_x = 0.0, acc_y = 0.0;
    long long sent = 0, failed = 0;

    void send(INPUT& in) {
        if (dry) {
            sent++;
            return;
        }
        if (SendInput(1, &in, sizeof(INPUT)) == 1) sent++;
        else failed++;
    }

    void emit(const Op& o) {
        INPUT in;
        ZeroMemory(&in, sizeof(in));
        in.type = INPUT_MOUSE;
        switch (o.kind) {
            case Op::Move: {
                int dx = o.dx, dy = o.dy;
                if (gain_x != 1.0 || gain_y != 1.0) {
                    acc_x += o.dx * gain_x;
                    acc_y += o.dy * gain_y;
                    dx = (int)acc_x;
                    dy = (int)acc_y;
                    acc_x -= dx;
                    acc_y -= dy;
                }
                if (!dx && !dy) return;
                in.mi.dx = dx;
                in.mi.dy = dy;
                in.mi.dwFlags = MOUSEEVENTF_MOVE;
                break;
            }
            case Op::LDown:
                in.mi.dwFlags = MOUSEEVENTF_LEFTDOWN;
                break;
            case Op::LUp:
                in.mi.dwFlags = MOUSEEVENTF_LEFTUP;
                break;
            case Op::RDown:
                in.mi.dwFlags = MOUSEEVENTF_RIGHTDOWN;
                break;
            case Op::RUp:
                in.mi.dwFlags = MOUSEEVENTF_RIGHTUP;
                break;
            case Op::VScroll:
                in.mi.dwFlags = MOUSEEVENTF_WHEEL;
                in.mi.mouseData = (DWORD)o.d;
                break;
            case Op::HScroll:
                in.mi.dwFlags = MOUSEEVENTF_HWHEEL;
                in.mi.mouseData = (DWORD)o.d;
                break;
        }
        send(in);
    }

    void emit(const std::vector<Op>& ops) {
        for (const Op& o : ops) emit(o);
    }

    // Only the ops appended by the latest feed/tick call (ops accumulate in the recognizer).
    void emit_range(const std::vector<Op>& ops, size_t from) {
        for (size_t i = from; i < ops.size(); i++) emit(ops[i]);
    }
};

static std::string op_str(const Op& o) {
    char b[64];
    switch (o.kind) {
        case Op::Move:
            snprintf(b, sizeof b, "M(%d,%d)", o.dx, o.dy);
            break;
        case Op::LDown:
            snprintf(b, sizeof b, "LDown");
            break;
        case Op::LUp:
            snprintf(b, sizeof b, "LUp");
            break;
        case Op::RDown:
            snprintf(b, sizeof b, "RDown");
            break;
        case Op::RUp:
            snprintf(b, sizeof b, "RUp");
            break;
        case Op::VScroll:
            snprintf(b, sizeof b, "VScroll(%d)", o.d);
            break;
        case Op::HScroll:
            snprintf(b, sizeof b, "HScroll(%d)", o.d);
            break;
    }
    return b;
}

static std::string ops_str(const std::vector<Op>& ops, size_t from) {
    std::string s;
    for (size_t i = from; i < ops.size(); i++) {
        if (!s.empty()) s += " ";
        s += op_str(ops[i]);
    }
    return s;
}

// ───────────────────────────── Windows mouse settings (EPP) ─────────────────────────────
struct MouseSettings {
    int thr1 = 6, thr2 = 10, accel = 1, speed = 10;
    bool valid = false;
};

static std::wstring state_path() {
    wchar_t* lad = nullptr;
    size_t n = 0;
    _wdupenv_s(&lad, &n, L"LOCALAPPDATA");
    std::wstring p = (lad ? lad : L".");
    free(lad);
    p += L"\\mactouch";
    CreateDirectoryW(p.c_str(), nullptr);
    return p + L"\\state.txt";
}

static MouseSettings read_mouse() {
    MouseSettings s;
    int p[3] = {0, 0, 0};
    if (SystemParametersInfoW(SPI_GETMOUSE, 0, p, 0)) {
        s.thr1 = p[0];
        s.thr2 = p[1];
        s.accel = p[2];
        s.valid = true;
    }
    int sp = 10;
    if (SystemParametersInfoW(SPI_GETMOUSESPEED, 0, &sp, 0)) s.speed = sp;
    return s;
}

static bool apply_mouse(const MouseSettings& s) {
    int p[3] = {s.thr1, s.thr2, s.accel};
    // SPI_SETMOUSE: pvParam -> int[3]; SPI_SETMOUSESPEED: uiParam = 0, pvParam = speed value.
    BOOL a = SystemParametersInfoW(SPI_SETMOUSE, 0, p, SPIF_UPDATEINIFILE | SPIF_SENDCHANGE);
    BOOL b = SystemParametersInfoW(SPI_SETMOUSESPEED, 0, (PVOID)(INT_PTR)s.speed,
                                   SPIF_UPDATEINIFILE | SPIF_SENDCHANGE);
    return a && b;
}

static MouseSettings neutral_mouse() {
    MouseSettings s;
    s.thr1 = 0;
    s.thr2 = 0;
    s.accel = 0;
    s.speed = 10;
    return s;
}

static void save_state(const MouseSettings& s) {
    FILE* f = _wfopen(state_path().c_str(), L"w");
    if (!f) return;
    fprintf(f, "%d %d %d %d\n", s.thr1, s.thr2, s.accel, s.speed);
    fclose(f);
}

static bool load_state(MouseSettings* s) {
    FILE* f = _wfopen(state_path().c_str(), L"r");
    if (!f) return false;
    int a = 0, b = 0, c = 0, d = 0;
    bool ok = fscanf(f, "%d %d %d %d", &a, &b, &c, &d) == 4;
    fclose(f);
    if (!ok) return false;
    s->thr1 = a;
    s->thr2 = b;
    s->accel = c;
    s->speed = d;
    s->valid = true;
    return true;
}

static void clear_state() { DeleteFileW(state_path().c_str()); }

// ───────────────────────────── console control ─────────────────────────────
static std::atomic<bool> g_stop{false};

static BOOL WINAPI ctrl_handler(DWORD type) {
    if (type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT || type == CTRL_CLOSE_EVENT ||
        type == CTRL_SHUTDOWN_EVENT) {
        g_stop = true;
        return TRUE;
    }
    return FALSE;
}

// ───────────────────────────── `mactouch run` ─────────────────────────────
struct RunOptions {
    bool no_epp = false;
    double gain = 1.0;
    double gain_x = 1.0, gain_y = 1.0;  // effective per-axis scale = gain * screen/reference
};

static int cmd_run(const RunOptions& opt) {
    // At logon the filter/trackpad may need a moment to come up: wait up to 60 s for the
    // control device before giving up.
    HANDLE dev = open_control_device();
    for (int i = 0; dev == INVALID_HANDLE_VALUE && i < 120 && !g_stop; i++) {
        if (i == 0)
            fprintf(stderr,
                    "mactouch: waiting for the mactouchpump2 filter (\\\\.\\mactouchpump2)...\n");
        Sleep(500);
        dev = open_control_device();
    }
    if (dev == INVALID_HANDLE_VALUE) {
        fprintf(stderr,
                "mactouch: cannot open \\\\.\\mactouchpump2 — is the mactouchpump2 filter installed "
                "and the trackpad present?\n");
        return 2;
    }
    Diag dg;
    ZeroMemory(&dg, sizeof dg);
    if (get_diag(dev, &dg)) {
        printf("filter: detour=%ld modeSwitched=%ld fwdFails=%ld transportSent=%ld dropped=%ld\n",
               dg.DetourResult, dg.ModeSwitched, dg.FwdFailCount, dg.TransportSent, dg.CntDropped);
        log_line(("filter: detour=" + std::to_string(dg.DetourResult) +
                  " modeSwitched=" + std::to_string(dg.ModeSwitched) +
                  " fwdFails=" + std::to_string(dg.FwdFailCount) +
                  " transportSent=" + std::to_string(dg.TransportSent) +
                  " cntInternal=" + std::to_string(dg.CntInternal))
                     .c_str());
        if (dg.ModeSwitched == 0)
            printf("mactouch: warning: filter has not switched the pad to multitouch mode yet "
                   "(it retries every 2 s)\n");
    } else {
        printf("mactouch: warning: filter diag ioctl failed\n");
    }

    // Windows' own pointer curve: 1:1 while we run (thresholds 0/0, speed 10), restored on exit.
    MouseSettings saved = read_mouse();
    bool neutral = false;
    if (!opt.no_epp) {
        save_state(saved);
        MouseSettings nm = neutral_mouse();
        neutral = apply_mouse(nm);
        printf("mouse settings: saved thr=%d/%d accel=%d speed=%d -> set 0/0/0 speed 10 (%s)\n",
               saved.thr1, saved.thr2, saved.accel, saved.speed, neutral ? "ok" : "FAILED");
    } else {
        printf("mouse settings: --no-epp (Windows pointer settings left alone)\n");
    }

    SetConsoleCtrlHandler(ctrl_handler, TRUE);

    Recognizer rec;
    Emitter em;
    em.gain_x = opt.gain_x;
    em.gain_y = opt.gain_y;
    std::mutex rec_mu;
    std::atomic<long long> frames{0}, non_touch{0}, rx_bytes{0};
    std::atomic<uint64_t> last_frame_t_ns{0};
    int64_t t0 = qpc_now();

    std::thread reader([&] {
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
        uint8_t buf[256];
        int64_t prev_qpc_ns = -1;
        while (!g_stop) {
            DWORD got = 0;
            BOOL ok = DeviceIoControl(dev, IOCTL_MACTOUCH_READ_FRAME, nullptr, 0, buf,
                                      sizeof buf, &got, nullptr);
            if (!ok) {
                DWORD e = GetLastError();
                if (g_stop) break;
                char b[128];
                snprintf(b, sizeof b, "READ_FRAME failed err=%lu — reopening in 500 ms", e);
                log_line(b);
                printf("mactouch: %s\n", b);
                CloseHandle(dev);
                Sleep(500);
                for (int attempt = 0; attempt < 600 && !g_stop; attempt++) {
                    dev = open_control_device();
                    if (dev != INVALID_HANDLE_VALUE) break;
                    Sleep(500);
                }
                if (g_stop) break;
                if (dev == INVALID_HANDLE_VALUE) {
                    printf("mactouch: control device gone; giving up\n");
                    g_stop = true;
                    break;
                }
                continue;
            }
            int64_t now = qpc_ns(t0);
            int64_t dt_ns = prev_qpc_ns >= 0 ? now - prev_qpc_ns : 0;
            prev_qpc_ns = now;
            rx_bytes += got;
            RawFrame rf[2];
            int nf = decode_report(buf, (int)got, rf, 2);
            if (nf == 0) {
                non_touch++;
                continue;
            }
            frames++;
            uint64_t tns = (uint64_t)now;
            last_frame_t_ns = tns;
            for (int i = 0; i < nf; i++) {
                Frame fr = raw_to_frame(rf[i], tns);
                std::lock_guard<std::mutex> lk(rec_mu);
                size_t before = rec.ops().size();
                rec.feed_frame(fr);
                em.emit_range(rec.ops(), before);
                if (g_log) {
                    char b[512];
                    std::string ids;
                    for (const Touch& t : fr.touches) {
                        if (!ids.empty()) ids += ",";
                        ids += std::to_string(t.id);
                    }
                    std::string ops = ops_str(rec.ops(), before);
                    snprintf(b, sizeof b,
                             "t=%.3f ms dt=%.3f ms qpc_ns=%lld n=%zu ids=%s click=%d len=%lu "
                             "ch=%d ts=%d ops=%s",
                             tns / 1e6, dt_ns / 1e6, (long long)now, fr.touches.size(),
                             ids.c_str(), fr.click ? 1 : 0, (unsigned long)got, rf[i].clicks,
                             rf[i].ts, ops.c_str());
                    log_line(b);
                }
            }
        }
    });

    // ~60 Hz momentum ticker (only active while the recognizer is in momentum mode).
    std::thread ticker([&] {
        while (!g_stop) {
            Sleep(16);
            std::lock_guard<std::mutex> lk(rec_mu);
            if (rec.mode() == Recognizer::Mode::Momentum) {
                uint64_t now = (uint64_t)qpc_ns(t0);
                size_t before = rec.ops().size();
                rec.tick(now);
                if (rec.ops().size() > before) {
                    em.emit_range(rec.ops(), before);
                    if (g_log) {
                        char b[256];
                        snprintf(b, sizeof b, "tick qpc_ns=%lld ops=%s", (long long)now,
                                 ops_str(rec.ops(), before).c_str());
                        log_line(b);
                    }
                }
            }
        }
    });

    HANDLE stop_event = CreateEventW(nullptr, TRUE, FALSE, L"mactouch_stop_event");
    if (stop_event) {
        // The engine may run elevated (logon task, RunLevel Highest): relabel the stop event
        // Medium integrity so an unelevated `mactouch.exe stop` can still signal it.
        PSECURITY_DESCRIPTOR sd = nullptr;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(L"S:(ML;;NW;;;ME)", SDDL_REVISION_1, &sd, nullptr)) {
            BOOL present = FALSE, defaulted = FALSE;
            PACL sacl = nullptr;
            if (GetSecurityDescriptorSacl(sd, &present, &sacl, &defaulted) && present)
                SetSecurityInfo(stop_event, SE_KERNEL_OBJECT, LABEL_SECURITY_INFORMATION, nullptr, nullptr, nullptr, sacl);
            LocalFree(sd);
        }
    }
    printf("mactouch: running - touch the pad; Ctrl-C or `mactouch.exe stop` ends it\n");
    while (!g_stop) {
        // no keyboard shortcuts here: the engine runs unattended (logon task); stop it with
        // `mactouch.exe stop` or Ctrl-C in its console.
        if (stop_event && WaitForSingleObject(stop_event, 20) == WAIT_OBJECT_0) g_stop = true;
        if (!stop_event) Sleep(20);
    }
    if (stop_event) {
        ResetEvent(stop_event);
        CloseHandle(stop_event);
    }
    // wake the reader (blocking ioctl) and join the threads
    CancelSynchronousIo((HANDLE)reader.native_handle());
    reader.join();
    ticker.join();
    CloseHandle(dev);

    bool restored = false;
    if (neutral) {
        restored = apply_mouse(saved);
        clear_state();
    }
    printf("mactouch: stopped — frames=%lld non-touch-reports=%lld bytes=%lld sent=%lld "
           "failed=%lld%s\n",
           (long long)frames.load(), (long long)non_touch.load(), (long long)rx_bytes.load(),
           em.sent, em.failed, neutral ? (restored ? "; mouse settings restored" : "; RESTORE FAILED") : "");
    return 0;
}

// ───────────────────────────── `mactouch replay` ─────────────────────────────
struct ReplayFrame {
    std::string scenario;
    Frame fr;
};

static bool read_file_lines(const char* path, std::vector<std::string>& lines) {
    FILE* f = fopen(path, "rb");
    if (!f) return false;
    char buf[8192];
    while (fgets(buf, sizeof buf, f)) {
        size_t n = strlen(buf);
        while (n && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = 0;
        lines.push_back(buf);
    }
    fclose(f);
    return true;
}

static std::string trim(const std::string& s) {
    size_t a = 0, b = s.size();
    while (a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r')) a++;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r')) b--;
    return s.substr(a, b - a);
}

static std::vector<std::string> split_char(const std::string& s, char d, bool keep_empty) {
    std::vector<std::string> out;
    size_t start = 0;
    for (size_t i = 0; i <= s.size(); i++) {
        if (i == s.size() || s[i] == d) {
            std::string p = s.substr(start, i - start);
            if (keep_empty || !p.empty()) out.push_back(p);
            start = i + 1;
        }
    }
    return out;
}

static bool parse_frames_tsv(const char* path, std::vector<ReplayFrame>& out) {
    std::vector<std::string> lines;
    if (!read_file_lines(path, lines)) return false;
    for (const std::string& line : lines) {
        if (trim(line).empty()) continue;
        std::vector<std::string> p = split_char(line, '\t', true);
        if (p.size() < 4) continue;
        ReplayFrame rf;
        rf.scenario = p[0];
        double t_ms = strtod(p[1].c_str(), nullptr);
        rf.fr.t_ns = (uint64_t)llround(t_ms * 1e6);
        rf.fr.click = trim(p[2]) == "1";
        std::string rest = trim(p[3]);
        if (!rest.empty()) {
            for (const std::string& item : split_char(rest, ';', false)) {
                std::vector<std::string> f = split_char(trim(item), ',', false);
                if (f.size() < 3) continue;
                Touch t;
                t.id = atoi(f[0].c_str());
                t.x_mm = strtod(f[1].c_str(), nullptr);
                t.y_mm = strtod(f[2].c_str(), nullptr);
                rf.fr.touches.push_back(t);
            }
        }
        out.push_back(rf);
    }
    return true;
}

static int cmd_replay(const char* frames_path, double speed, bool dry, const RunOptions& opt) {
    std::vector<ReplayFrame> frames;
    if (!parse_frames_tsv(frames_path, frames) || frames.empty()) {
        fprintf(stderr, "mactouch: cannot read frames from %s\n", frames_path);
        return 2;
    }
    if (speed <= 0) speed = 1.0;
    MouseSettings saved = read_mouse();
    bool neutral = false;
    if (!opt.no_epp && !dry) {
        save_state(saved);
        neutral = apply_mouse(neutral_mouse());
    }
    SetConsoleCtrlHandler(ctrl_handler, TRUE);
    Emitter em;
    em.dry = dry;
    em.gain_x = opt.gain_x;
    em.gain_y = opt.gain_y;
    int64_t t0 = qpc_now();
    int64_t t0_ns = qpc_ns(t0);
    const double tick_ms = Config().momentum_tick_ms;

    auto wait_until_ns = [&](double rel_ns) {
        double target = rel_ns / speed;
        while (!g_stop) {
            double now = (double)qpc_ns(t0);
            if (now >= target) break;
            double remain = target - now;
            Sleep((DWORD)(remain > 2e6 ? 1 : 0));
        }
    };

    Recognizer rec;
    std::string cur_sc;
    bool have_prev = false;
    uint64_t prev_t = 0;
    long long nframes = 0, nscen = 0;
    for (const ReplayFrame& rf : frames) {
        if (g_stop) break;
        if (rf.scenario != cur_sc) {
            cur_sc = rf.scenario;
            rec = Recognizer();
            have_prev = false;
            nscen++;
        }
        wait_until_ns((double)rf.fr.t_ns);
        if (have_prev && rec.mode() == Recognizer::Mode::Momentum) {
            double t = (double)prev_t + tick_ms * 1e6;
            while (t < (double)rf.fr.t_ns) {
                size_t before = rec.ops().size();
                rec.tick((uint64_t)(int64_t)t);
                if (rec.ops().size() > before) em.emit_range(rec.ops(), before);
                t += tick_ms * 1e6;
            }
        }
        prev_t = rf.fr.t_ns;
        have_prev = true;
        size_t before = rec.ops().size();
        rec.feed_frame(rf.fr);
        em.emit_range(rec.ops(), before);
        nframes++;
        if (dry && rec.ops().size() > before) {
            printf("%.3f %s\n", rf.fr.t_ns / 1e6, ops_str(rec.ops(), before).c_str());
        }
    }
    // drain momentum after the last frame (like run_frames)
    if (!g_stop && rec.mode() == Recognizer::Mode::Momentum) {
        double t = (double)prev_t;
        for (int k = 0; k < 2500 && !g_stop; k++) {
            wait_until_ns(t + tick_ms * 1e6);
            t += tick_ms * 1e6;
            size_t before = rec.ops().size();
            rec.tick((uint64_t)(int64_t)t);
            em.emit_range(rec.ops(), before);
            if (rec.mode() != Recognizer::Mode::Momentum) break;
            if (dry && rec.ops().size() > before) {
                printf("%.3f %s\n", t / 1e6, ops_str(rec.ops(), before).c_str());
            }
        }
    }
    bool restored = false;
    if (neutral) {
        restored = apply_mouse(saved);
        clear_state();
    }
    printf("mactouch replay: %lld frames, %lld scenarios, sent=%lld failed=%lld%s%s\n", nframes,
           nscen, em.sent, em.failed,
           neutral ? (restored ? "; mouse settings restored" : "; RESTORE FAILED") : "",
           dry ? " (dry)" : "");
    return 0;
}

// ───────────────────────────── `mactouch selftest` / `mactouch stop` ─────────────────────────────
static int cmd_selftest(const char* frames, const char* expected) {
    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(nullptr, exe, MAX_PATH);
    std::wstring dir(exe);
    size_t slash = dir.find_last_of(L"\\/");
    if (slash != std::wstring::npos) dir.resize(slash);
    std::wstring test = dir + L"\\mactouch_recognizer_test.exe";

    auto widen = [](const char* s) {
        int n = MultiByteToWideChar(CP_ACP, 0, s, -1, nullptr, 0);
        std::wstring w(n ? n - 1 : 0, L'\0');
        if (n > 1) MultiByteToWideChar(CP_ACP, 0, s, -1, &w[0], n);
        return w;
    };
    std::wstring cmd = L"\"" + test + L"\" selftest \"" + widen(frames) + L"\" \"" +
                       widen(expected) + L"\"";
    STARTUPINFOW si;
    ZeroMemory(&si, sizeof si);
    si.cb = sizeof si;
    PROCESS_INFORMATION pi;
    ZeroMemory(&pi, sizeof pi);
    std::vector<wchar_t> cmdline(cmd.begin(), cmd.end());
    cmdline.push_back(0);
    if (!CreateProcessW(test.c_str(), cmdline.data(), nullptr, nullptr, TRUE, 0, nullptr, nullptr,
                        &si, &pi)) {
        fprintf(stderr, "mactouch: cannot start %ls (build it with build_recognizer_test.bat)\n",
                test.c_str());
        return 2;
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 2;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hProcess);
    CloseHandle(pi.hThread);
    return (int)code;
}

static int cmd_stop() {
    // If an engine is running, ask it to stop (it restores the settings and deletes the state).
    HANDLE ev = OpenEventW(EVENT_MODIFY_STATE, FALSE, L"mactouch_stop_event");
    if (ev) {
        SetEvent(ev);
        CloseHandle(ev);
        printf("mactouch stop: signalled the running engine\n");
        for (int i = 0; i < 60; i++) {
            Sleep(50);
            MouseSettings probe;
            if (!load_state(&probe)) break;
        }
    }
    MouseSettings s;
    if (!load_state(&s)) {
        printf("mactouch stop: no saved mouse settings found (nothing to restore)\n");
        return 0;
    }
    bool ok = apply_mouse(s);
    clear_state();
    printf("mactouch stop: restored mouse settings thr=%d/%d accel=%d speed=%d (%s)\n", s.thr1,
           s.thr2, s.accel, s.speed, ok ? "ok" : "FAILED");
    return ok ? 0 : 1;
}

// ───────────────────────────── main ─────────────────────────────
static void usage() {
    printf("usage:\n"
           "  mactouch run [--no-epp] [--log <file>] [--gain <x>]\n"
           "  mactouch replay <frames.tsv> [--speed <x>] [--dry] [--no-epp] [--log <file>] [--gain <x>]\n"
           "  mactouch selftest <frames.tsv> <expected.csv>\n"
           "  mactouch stop\n");
}

int main(int argc, char** argv) {
    SetConsoleOutputCP(CP_UTF8);
    setvbuf(stdout, nullptr, _IONBF, 0);
    SetProcessDPIAware();  // screen metrics below must be physical pixels
    if (argc < 2) {
        usage();
        return 2;
    }
    std::string cmd = argv[1];
    const char* log_path = nullptr;
    bool no_epp = false;
    double gain = 1.0;
    double speed = 1.0;
    bool dry = false;
    std::vector<std::string> pos;
    for (int i = 2; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--log" && i + 1 < argc) log_path = argv[++i];
        else if (a == "--gain" && i + 1 < argc) gain = atof(argv[++i]);
        else if (a == "--speed" && i + 1 < argc) speed = atof(argv[++i]);
        else if (a == "--no-epp") no_epp = true;
        else if (a == "--no-suppress") { /* inherent: the filter's mode switch suppresses the mouse collection */ }
        else if (a == "--dry") dry = true;
        else pos.push_back(a);
    }
    if (log_path) g_log = fopen(log_path, "w");

    RunOptions opt;
    opt.no_epp = no_epp;
    opt.gain = gain;
    // Pointer gain table was fitted on a 2048x1152 display (the Mac reference): the same
    // physical finger motion should cover the same fraction of the screen, so scale the
    // emitted pixel deltas by screen / reference, per axis.
    int sw = GetSystemMetrics(SM_CXSCREEN), sh = GetSystemMetrics(SM_CYSCREEN);
    double res_x = sw / 2048.0, res_y = sh / 1152.0;
    opt.gain_x = gain * res_x;
    opt.gain_y = gain * res_y;
    printf("screen %dx%d -> gain scale x%.4f y%.4f (reference 2048x1152%s)\n", sw, sh,
           opt.gain_x, opt.gain_y, gain != 1.0 ? ", times --gain" : "");
    int rc = 0;
    if (cmd == "run") rc = cmd_run(opt);
    else if (cmd == "replay") {
        if (pos.empty()) {
            usage();
            rc = 2;
        } else rc = cmd_replay(pos[0].c_str(), speed, dry, opt);
    } else if (cmd == "selftest") {
        if (pos.size() < 2) {
            usage();
            rc = 2;
        } else rc = cmd_selftest(pos[0].c_str(), pos[1].c_str());
    } else if (cmd == "stop") rc = cmd_stop();
    else {
        usage();
        rc = 2;
    }
    if (g_log) fclose(g_log);
    return rc;
}
