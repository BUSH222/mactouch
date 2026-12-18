// mactouch_probe.cpp — Windows-side probe + decoder conformance test for the Magic Trackpad 2.
//
// NOT COMPILED OR RUN YET (written on macOS in step 1; step 2 compiles it on the Boot Camp
// machine). Build with MSVC (x64 Native Tools prompt):
//     cl /O2 /EHsc mactouch_probe.cpp /link setupapi.lib hid.lib
// or with clang-cl / MinGW equivalent.
//
// Commands:
//     mactouch_probe probe                     list HID top-level collections (VID/PID, page/usage, sizes, hardware id)
//     mactouch_probe desc --vid 04C --pid 0265 dump the raw report descriptor of matching collections
//     mactouch_probe decode [vectors.txt]      run the decoder against the conformance vectors
//     mactouch_probe read --vid 04C --pid 0265 --page FF00 --usage 0B [--mode-switch] [--seconds 10]
//                                              overlapped ReadFile loop, decode report 0x31, print frames
//     mactouch_probe inject [n]                SendInput smoke test (n relative moves + left click)
//
// Decoder rules: docs are MAPPING.md §1 (Linux hid-magicmouse TP2 layout): report 0x31 (BT,
// 4-byte prefix) / 0x02 (USB, 12-byte prefix), N x 9-byte touches, x/y 13-bit signed with y
// stored negated; 0xF7 wraps two reports (data[1] = length of the first).
// Calibration: X -3678..3934 (160.0 mm), Y -2479..2586 (114.9 mm).

#include <windows.h>
#include <setupapi.h>
#include <hidsdi.h>
#include <hidpi.h>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <cstdint>
#include <string>
#include <vector>

#ifndef IOCTL_HID_GET_REPORT_DESCRIPTOR
// kernel-mode HID ioctl; not declared in the user-mode SDK headers (hidclass.h) but honoured
// by the HID class driver for handles opened with read access
#define IOCTL_HID_GET_REPORT_DESCRIPTOR 0x000B0000
#endif

#if defined(_MSC_VER)
#define strtok_r strtok_s   // MSVC spells the re-entrant strtok differently
#endif

static const double X_MIN = -3678, X_MAX = 3934, X_MM = 160.0;
static const double Y_MIN = -2479, Y_MAX = 2586, Y_MM = 114.9;
static const double X_UPMM = (X_MAX - X_MIN) / X_MM;   // 47.575
static const double Y_UPMM = (Y_MAX - Y_MIN) / Y_MM;   // 44.084

struct Touch {
    int id = 0, st = 0, x = 0, y = 0, orient = 0, size = 0, press = 0, major = 0, minor = 0;
};

static int s13(int v) { v &= 0x1FFF; return (v & 0x1000) ? v - 0x2000 : v; }

struct Frame {
    int rid = 0, clicks = 0, click = 0, ts = 0, n = 0;
    Touch t[16];
};

// returns number of frames produced (0..2); frames[] holds them.
static int decode_report(const uint8_t* d, int len, Frame* out) {
    if (len < 1) return 0;
    int rid = d[0];
    if (rid == 0xF7) {
        if (len < 2) return 0;
        int n1 = d[1];
        if (n1 < 0 || 2 + n1 > len) return 0;
        Frame a[2] = {}, b[2] = {};
        int na = decode_report(d + 2, n1, a);
        int nb = decode_report(d + 2 + n1, len - 2 - n1, b);
        int k = 0;
        for (int i = 0; i < na && k < 2; i++) out[k++] = a[i];
        for (int i = 0; i < nb && k < 2; i++) out[k++] = b[i];
        return k;
    }
    int prefix;
    if (rid == 0x31) prefix = 4;
    else if (rid == 0x02) prefix = 12;
    else return 0;
    if (len < prefix || (len - prefix) % 9 != 0) return 0;
    int n = (len - prefix) / 9;
    if (n > 15) return 0;
    Frame& f = out[0];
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
        Touch& c = f.t[i];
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

static int hex2bin(const char* hex, uint8_t* out, int maxout) {
    int n = 0;
    for (const char* p = hex; p[0] && p[1]; p += 2) {
        if (n >= maxout) break;
        auto v = [](char c) -> int {
            if (c >= '0' && c <= '9') return c - '0';
            if (c >= 'a' && c <= 'f') return c - 'a' + 10;
            if (c >= 'A' && c <= 'F') return c - 'A' + 10;
            return 0;
        };
        out[n++] = (uint8_t)((v(p[0]) << 4) | v(p[1]));
    }
    return n;
}

// ───────────── conformance vectors ─────────────
static int cmd_decode(const char* path) {
    FILE* f = fopen(path, "r");
    if (!f) { printf("cannot open %s\n", path); return 2; }
    char line[4096];
    int total = 0, bad = 0;
    while (fgets(line, sizeof line, f)) {
        char* save = nullptr;
        char* sc = strtok_r(line, "\t\r\n", &save);
        char* idx = strtok_r(nullptr, "\t\r\n", &save);
        char* hex = strtok_r(nullptr, "\t\r\n", &save);
        char* clicks = strtok_r(nullptr, "\t\r\n", &save);
        char* nstr = strtok_r(nullptr, "\t\r\n", &save);
        char* tou = strtok_r(nullptr, "", &save);
        if (!sc || !idx || !hex || !clicks || !nstr) continue;
        if (tou) { while (*tou == ' ' || *tou == '\t') tou++; }
        uint8_t bin[256];
        int blen = hex2bin(hex, bin, sizeof bin);
        Frame fr[2] = {};
        int nf = decode_report(bin, blen, fr);
        total++;
        int expl_n = atoi(nstr), expl_clicks = atoi(clicks);
        if (nf != 1) { if (bad < 10) printf("FAIL %s#%s: frames=%d\n", sc, idx, nf); bad++; continue; }
        Frame& F = fr[0];
        if (F.clicks != expl_clicks || F.n != expl_n) {
            bad++; if (bad < 10) printf("FAIL %s#%s: clicks %d/%d n %d/%d\n", sc, idx, F.clicks, expl_clicks, F.n, expl_n);
            continue;
        }
        if (expl_n > 0 && tou) {
            char* tsave = nullptr;
            int k = 0;
            bool ok = true;
            for (char* item = strtok_r(tou, ";", &tsave); item && k < expl_n; item = strtok_r(nullptr, ";", &tsave), k++) {
                int id, st, x, y, orient, size, press, maj, mn;
                if (sscanf(item, "%d,%d,%d,%d,%d,%d,%d,%d,%d", &id, &st, &x, &y, &orient, &size, &press, &maj, &mn) != 9) { ok = false; break; }
                const Touch& t = F.t[k];
                if (t.id != id || t.st != st || t.x != x || t.y != y || t.orient != orient ||
                    t.size != size || t.press != press || t.major != maj || t.minor != mn) {
                    ok = false;
                    if (bad < 10) printf("FAIL %s#%s touch %d: got id%d st%d x%d y%d o%d s%d p%d mj%d mn%d want id%d st%d x%d y%d o%d s%d p%d mj%d mn%d\n",
                                         sc, idx, k, t.id, t.st, t.x, t.y, t.orient, t.size, t.press, t.major, t.minor,
                                         id, st, x, y, orient, size, press, maj, mn);
                    break;
                }
            }
            if (!ok) { bad++; continue; }
        }
    }
    fclose(f);
    printf("vectors: %d  mismatches: %d  -> %s\n", total, bad, bad == 0 ? "ALL OK" : "FAILURES");
    return bad == 0 ? 0 : 1;
}

// ───────────── enumeration ─────────────
struct Iface {
    std::wstring path;
    std::wstring hwid;
    USHORT vid = 0, pid = 0, page = 0, usage = 0;
    USHORT inLen = 0, featLen = 0;
    wchar_t product[128] = {};
};

static bool open_hid(const std::wstring& path, HANDLE* out, bool rw = true) {
    *out = CreateFileW(path.c_str(), (rw ? (GENERIC_READ | GENERIC_WRITE) : GENERIC_READ),
                       FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
                       FILE_FLAG_OVERLAPPED, nullptr);
    return *out != INVALID_HANDLE_VALUE;
}

static bool open_hid_any(const std::wstring& path, HANDLE* out) {
    // prefer read/write (needed for read/inject commands); a mouse collection is owned
    // exclusively by mouhid, but opening with access 0 still yields attributes and caps
    if (open_hid(path, out)) return true;
    *out = CreateFileW(path.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                       OPEN_EXISTING, 0, nullptr);
    return *out != INVALID_HANDLE_VALUE;
}

static bool describe(const std::wstring& path, Iface* info) {
    HANDLE h;
    if (!open_hid_any(path, &h)) return false;
    HIDD_ATTRIBUTES a{sizeof(a)};
    HidD_GetAttributes(h, &a);
    PHIDP_PREPARSED_DATA pp = nullptr;
    HIDP_CAPS caps{};
    if (HidD_GetPreparsedData(h, &pp)) { HidP_GetCaps(pp, &caps); HidD_FreePreparsedData(pp); }
    info->vid = a.VendorID; info->pid = a.ProductID;
    info->page = caps.UsagePage; info->usage = caps.Usage;
    info->inLen = caps.InputReportByteLength; info->featLen = caps.FeatureReportByteLength;
    HidD_GetProductString(h, info->product, sizeof(info->product));
    CloseHandle(h);
    return true;
}

static std::vector<Iface> enumerate() {
    std::vector<Iface> v;
    GUID guid; HidD_GetHidGuid(&guid);
    HDEVINFO set = SetupDiGetClassDevsW(&guid, nullptr, nullptr, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    if (set == INVALID_HANDLE_VALUE) return v;
    for (DWORD i = 0;; i++) {
        SP_DEVICE_INTERFACE_DATA ifd{sizeof(ifd)};
        if (!SetupDiEnumDeviceInterfaces(set, nullptr, &guid, i, &ifd)) break;
        DWORD req = 0;
        SetupDiGetDeviceInterfaceDetailW(set, &ifd, nullptr, 0, &req, nullptr);
        std::vector<BYTE> buf(req);
        auto* det = (SP_DEVICE_INTERFACE_DETAIL_DATA_W*)buf.data();
        det->cbSize = sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W);
        SP_DEVINFO_DATA did{sizeof(did)};
        if (!SetupDiGetDeviceInterfaceDetailW(set, &ifd, det, req, &req, &did)) continue;
        Iface info; info.path = det->DevicePath;
        wchar_t hwid[512] = {}; DWORD typ = 0;
        if (SetupDiGetDeviceRegistryPropertyW(set, &did, SPDRP_HARDWAREID, &typ, (PBYTE)hwid, sizeof hwid, nullptr))
            info.hwid = hwid;
        if (describe(info.path, &info)) v.push_back(info);
    }
    SetupDiDestroyDeviceInfoList(set);
    return v;
}

static const wchar_t* base_name(const std::wstring& p) {
    auto k = p.rfind(L'\\');
    return k == std::wstring::npos ? p.c_str() : p.c_str() + k + 1;
}

static int cmd_probe(USHORT vid, USHORT pid) {
    auto v = enumerate();
    printf("HID collections: %zu\n", v.size());
    for (auto& i : v) {
        if (vid && i.vid != vid) continue;
        if (pid && i.pid != pid) continue;
        printf("vid=%04X pid=%04X page=%04X usage=%04X in=%u feat=%u %ls\n    %ls\n    hwid=%ls\n",
               i.vid, i.pid, i.page, i.usage, i.inLen, i.featLen, i.product, base_name(i.path), i.hwid.c_str());
    }
    return 0;
}

static int cmd_desc(USHORT vid, USHORT pid) {
    auto v = enumerate();
    for (auto& i : v) {
        if (i.vid != vid || i.pid != pid) continue;
        HANDLE h;
        if (!open_hid(i.path, &h, false)) { printf("cannot open page=%04X usage=%04X\n", i.page, i.usage); continue; }
        uint8_t buf[4096]; DWORD ret = 0;
        if (DeviceIoControl(h, IOCTL_HID_GET_REPORT_DESCRIPTOR, nullptr, 0, buf, sizeof buf, &ret, nullptr)) {
            printf("page=%04X usage=%04X desc[%lu]=", i.page, i.usage, ret);
            for (DWORD k = 0; k < ret && k < 256; k++) printf("%02x", buf[k]);
            printf("\n");
            wchar_t p[256] = {}; DWORD typ = 0;
            HDEVINFO set = SetupDiGetClassDevsW(nullptr, nullptr, nullptr, 0);
            if (set != INVALID_HANDLE_VALUE) SetupDiDestroyDeviceInfoList(set);
        } else {
            printf("page=%04X usage=%04X IOCTL_HID_GET_REPORT_DESCRIPTOR failed err=%lu\n", i.page, i.usage, GetLastError());
        }
        CloseHandle(h);
    }
    return 0;
}

// ───────────── read loop ─────────────
static int cmd_read(USHORT vid, USHORT pid, USHORT page, USHORT usage, bool modeSwitch, double seconds) {
    auto v = enumerate();
    Iface target; bool found = false;
    for (auto& i : v) {
        if (i.vid == vid && i.pid == pid && i.page == page && i.usage == usage) { target = i; found = true; break; }
    }
    if (!found) {
        printf("no collection vid=%04X pid=%04X page=%04X usage=%04X — run 'probe' first\n", vid, pid, page, usage);
        return 2;
    }
    HANDLE h;
    if (!open_hid(target.path, &h)) { printf("CreateFile failed err=%lu\n", GetLastError()); return 2; }
    printf("opened page=%04X usage=%04X inLen=%u (product %ls)\n", page, usage, target.inLen, target.product);
    if (modeSwitch) {
        uint8_t f[3] = {0xF1, 0x02, 0x01};
        BOOL ok = HidD_SetFeature(h, f, 3);
        printf("mode switch HidD_SetFeature(0xF1 02 01) -> %s (err=%lu)\n", ok ? "ok" : "FAILED", ok ? 0 : GetLastError());
    }
    BYTE buf[1024];
    if (target.inLen > sizeof buf) { printf("input report larger than 1024\n"); return 2; }
    HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    LARGE_INTEGER freq, t0; QueryPerformanceFrequency(&freq); QueryPerformanceCounter(&t0);
    OVERLAPPED ov{};
    ov.hEvent = ev;
    DWORD got = 0;
    BOOL r = ReadFile(h, buf, target.inLen, nullptr, &ov);
    if (!r && GetLastError() != ERROR_IO_PENDING) { printf("ReadFile failed err=%lu\n", GetLastError()); return 2; }
    int nframes = 0, nother = 0;
    LARGE_INTEGER deadline; QueryPerformanceCounter(&deadline);
    deadline.QuadPart += (LONGLONG)(seconds * freq.QuadPart);
    for (;;) {
        DWORD w = WaitForSingleObject(ev, 500);
        LARGE_INTEGER now; QueryPerformanceCounter(&now);
        if (now.QuadPart > deadline.QuadPart) break;
        if (w != WAIT_OBJECT_0) continue;
        if (!GetOverlappedResult(h, &ov, &got, FALSE)) { printf("GetOverlappedResult failed err=%lu\n", GetLastError()); break; }
        double ms = (double)(now.QuadPart - t0.QuadPart) * 1000.0 / (double)freq.QuadPart;
        Frame fr[2] = {};
        int nf = decode_report(buf, (int)got, fr);
        for (int k = 0; k < nf; k++) {
            Frame& F = fr[k];
            nframes++;
            printf("t=%8.2fms rid=%02X clicks=%d click=%d n=%d", ms, F.rid, F.clicks, F.click, F.n);
            for (int j = 0; j < F.n; j++) {
                const Touch& t = F.t[j];
                printf(" | id%d st%02X x%+5d y%+5d size%d press%d o%d", t.id, t.st, t.x, t.y, t.size, t.press, t.orient);
            }
            printf("\n");
        }
        if (nf == 0) {
            nother++;
            if (nother <= 5) {
                printf("t=%8.2fms raw report id=%02X len=%lu hex=", ms, buf[0], got);
                for (DWORD k = 0; k < got && k < 32; k++) printf("%02x", buf[k]);
                printf("\n");
            }
        }
        ResetEvent(ev);
        r = ReadFile(h, buf, target.inLen, nullptr, &ov);
        if (!r && GetLastError() != ERROR_IO_PENDING) { printf("ReadFile failed err=%lu\n", GetLastError()); break; }
    }
    CancelIoEx(h, &ov);
    CloseHandle(ev);
    CloseHandle(h);
    printf("decoded frames=%d other_reports=%d\n", nframes, nother);
    return 0;
}

// ───────────── SendInput smoke test ─────────────
static int cmd_inject(int n) {
    INPUT in{};
    in.type = INPUT_MOUSE;
    in.mi.dwFlags = MOUSEEVENTF_MOVE;
    in.mi.dx = 2; in.mi.dy = 1;
    for (int i = 0; i < n; i++) { SendInput(1, &in, sizeof in); Sleep(10); }
    INPUT c[2] = {};
    c[0].type = c[1].type = INPUT_MOUSE;
    c[0].mi.dwFlags = MOUSEEVENTF_LEFTDOWN; c[1].mi.dwFlags = MOUSEEVENTF_LEFTUP;
    SendInput(2, c, sizeof(INPUT));
    printf("sent %d moves + 1 left click\n", n);
    return 0;
}

static USHORT arghex(int argc, char** argv, const char* name, USHORT def) {
    for (int i = 1; i + 1 < argc; i++) if (strcmp(argv[i], name) == 0) return (USHORT)strtoul(argv[i + 1], nullptr, 16);
    return def;
}
static bool argflag(int argc, char** argv, const char* name) {
    for (int i = 1; i < argc; i++) if (strcmp(argv[i], name) == 0) return true;
    return false;
}
static double argnum(int argc, char** argv, const char* name, double def) {
    for (int i = 1; i + 1 < argc; i++) if (strcmp(argv[i], name) == 0) return atof(argv[i + 1]);
    return def;
}

static bool set_stdout_utf8() { return SetConsoleOutputCP(CP_UTF8) != 0; }

int main(int argc, char** argv) {
    set_stdout_utf8();
    if (argc < 2) {
        printf("usage: mactouch_probe probe|desc|decode|read|inject ...  (see header comment)\n");
        return 0;
    }
    std::string cmd = argv[1];
    USHORT vid = arghex(argc, argv, "--vid", 0x004C), pid = arghex(argc, argv, "--pid", 0x0265);
    if (cmd == "probe") return cmd_probe(vid, pid);
    if (cmd == "desc") return cmd_desc(vid, pid);
    if (cmd == "decode") return cmd_decode(argc > 2 ? argv[2] : "vectors.txt");
    if (cmd == "read") return cmd_read(vid, pid, arghex(argc, argv, "--page", 0xFF00), arghex(argc, argv, "--usage", 0x0B),
                                       argflag(argc, argv, "--mode-switch"), argnum(argc, argv, "--seconds", 10));
    if (cmd == "inject") return cmd_inject(argc > 2 ? atoi(argv[2]) : 20);
    printf("unknown command %s\n", cmd.c_str());
    return 2;
}
