// mactouch_verify.cpp — Windows counterpart of verify/mactouch-verify (macOS): a fullscreen
// black canvas that draws the recognizer's predicted cursor "dot" (white; yellow while the
// left button is held, red while the right button is held) from the trackpad contact frames,
// alongside the real OS cursor, so the two can be compared live and the error measured.
//
// Frames come from the mactouchpump2 kernel filter's control device (same path as the live
// engine mactouch.cpp): raw 0x31 reports -> recognizer (mactouch_recognizer.cpp, verified port
// of analysis/recognizer.py) -> dot. The click state is the report's click bit (no event tap
// needed on Windows).
//
// Keys:
//   space       resync the dot to the real cursor (HUD reports the error that had accumulated)
//   c           hide / show the real OS cursor
//   q           spawn a random target (orange disc, r = 22 px); a physical click with the dot
//               inside it = HIT, anywhere else = MISS (two-finger click counts too)
//   [ / ]       gain scale x0.9 / x1.1 (live tuning aid, shown in the HUD)
//   esc         quit
//
// HUD: err now, last resync error (dx, dy), resync count, gain scale, button state, target
// info / hits / misses, device status.
//
// Build: build_mactouch_verify.bat  (cl /O2 /EHsc /std:c++17 mactouch_verify.cpp mactouch_recognizer.cpp /link user32.lib gdi32.lib)
#include <windows.h>
#include <winternl.h>

#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "mactouch_recognizer.h"

#define IOCTL_MACTOUCH_GET_STATE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define IOCTL_MACTOUCH_READ_FRAME CTL_CODE(FILE_DEVICE_UNKNOWN, 0x801, METHOD_BUFFERED, FILE_ANY_ACCESS)

// ───────────────────────────── control device (the filter) ─────────────────────────────
typedef LONG(NTAPI* NtCreateFileFn)(PHANDLE, ACCESS_MASK, POBJECT_ATTRIBUTES, PIO_STATUS_BLOCK,
                                    PLARGE_INTEGER, ULONG, ULONG, ULONG, ULONG, PVOID, ULONG);

static HANDLE open_control_device() {
    HANDLE h = CreateFileW(L"\\\\.\\mactouchpump2", GENERIC_READ | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, 0,
                           nullptr);
    if (h != INVALID_HANDLE_VALUE) return h;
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

// ───────────────────────────── time ─────────────────────────────
static int64_t g_qpc_freq = 0;
static int64_t g_qpc_start = 0;

static uint64_t now_ns() {
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return (uint64_t)((double)(c.QuadPart - g_qpc_start) * 1e9 / (double)g_qpc_freq);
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
    int id = 0, st = 0, x = 0, y = 0;
};
struct RawFrame {
    int rid = 0, clicks = 0, click = 0, n = 0;
    RawTouch t[16];
};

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
    f.n = n;
    for (int i = 0; i < n; i++) {
        const uint8_t* t = d + prefix + i * 9;
        int xbits = t[0] | ((t[1] & 0x1F) << 8);
        int ybits = (t[1] >> 5) | (t[2] << 3) | ((t[3] & 0x03) << 11);
        RawTouch& c = f.t[i];
        c.x = s13(xbits);
        c.y = -s13(ybits);  // Linux hid-magicmouse convention (down-positive)
        c.st = t[3] & 0xC0;
        c.id = t[8] & 0x0F;
    }
    return 1;
}

static Frame raw_to_frame(const RawFrame& rf, uint64_t t_ns) {
    Frame fr;
    fr.t_ns = t_ns;
    fr.click = rf.click != 0;
    for (int i = 0; i < rf.n; i++) {
        const RawTouch& c = rf.t[i];
        if (c.st != 0x80) continue;
        Touch tc;
        tc.id = c.id;
        tc.x_mm = (c.x - X_MIN) / X_UPMM;
        tc.y_mm = (-c.y - Y_MIN) / Y_UPMM;  // back to up-positive (recognizer convention)
        fr.touches.push_back(tc);
    }
    return fr;
}

// ───────────────────────────── model ─────────────────────────────
struct Model {
    std::mutex mu;
    Recognizer rec;  // only touched by the reader thread
    double dot_x = 0, dot_y = 0;  // screen pixels (primary monitor, physical px)
    bool left_down = false, right_down = false;
    bool target = false;
    double tx = 0, ty = 0;
    double target_radius = 22.0;
    uint64_t target_born = 0;
    int hits = 0, misses = 0;
    int resyncs = 0;
    double last_err = -1, last_dx = 0, last_dy = 0, live_err = 0;
    std::string flash;
    bool flash_hit = false;
    uint64_t flash_until = 0;
    float gain_scale = 1.0f;
    // reader-fed status
    std::string status = "starting";
    long long frames = 0;
    double last_dt_ms = 0;
    bool cursor_hidden = false;
    double acc_x = 0, acc_y = 0;  // gain-scale fractional carry
};

static Model g_model;
static std::atomic<bool> g_quit{false};
static double g_res_x = 1.0, g_res_y = 1.0;  // screen / 2048x1152 reference (gain fit display)

static void os_cursor(double* x, double* y) {
    POINT p;
    GetCursorPos(&p);
    *x = p.x;
    *y = p.y;
}

static void do_click_locked() {
    if (!g_model.target) return;
    double d = std::hypot(g_model.dot_x - g_model.tx, g_model.dot_y - g_model.ty);
    char buf[160];
    if (d <= g_model.target_radius) {
        g_model.hits++;
        snprintf(buf, sizeof buf, "HIT   (dot %d px from centre)", (int)d);
        g_model.flash = buf;
        g_model.flash_hit = true;
        g_model.target = false;
    } else {
        g_model.misses++;
        snprintf(buf, sizeof buf, "MISS  (dot %d px from target centre, radius %d)", (int)d,
                 (int)g_model.target_radius);
        g_model.flash = buf;
        g_model.flash_hit = false;
    }
    g_model.flash_until = GetTickCount64() + 900;
}

static void do_resync() {
    std::lock_guard<std::mutex> lk(g_model.mu);
    double cx, cy;
    os_cursor(&cx, &cy);
    g_model.last_dx = cx - g_model.dot_x;
    g_model.last_dy = cy - g_model.dot_y;
    g_model.last_err = std::hypot(g_model.last_dx, g_model.last_dy);
    g_model.dot_x = cx;
    g_model.dot_y = cy;
    g_model.resyncs++;
}

static void spawn_target(int w, int h) {
    std::lock_guard<std::mutex> lk(g_model.mu);
    double cx, cy;
    os_cursor(&cx, &cy);
    double px = w / 2.0, py = h / 2.0;
    for (int i = 0; i < 50; i++) {
        px = 90 + (double)rand() / RAND_MAX * (w - 180);
        py = 170 + (double)rand() / RAND_MAX * (h - 260);
        if (std::hypot(px - cx, py - cy) > 60) break;
    }
    g_model.tx = px;
    g_model.ty = py;
    g_model.target = true;
    g_model.target_born = now_ns();
    g_model.flash = "target spawned";
    g_model.flash_hit = true;
    g_model.flash_until = GetTickCount64() + 600;
}

static void bump_gain(int dir) {
    std::lock_guard<std::mutex> lk(g_model.mu);
    float g = g_model.gain_scale * (dir > 0 ? 1.1f : 0.9f);
    if (g > 3.0f) g = 3.0f;
    if (g < 0.3f) g = 0.3f;
    g_model.gain_scale = g;
}

// ───────────────────────────── reader thread ─────────────────────────────
static void reader_thread() {
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
    uint8_t buf[256];
    HANDLE dev = INVALID_HANDLE_VALUE;
    int64_t prev_t = -1;
    while (!g_quit) {
        if (dev == INVALID_HANDLE_VALUE) {
            dev = open_control_device();
            if (dev == INVALID_HANDLE_VALUE) {
                std::lock_guard<std::mutex> lk(g_model.mu);
                g_model.status = "waiting for \\\\.\\mactouchpump2 (is the filter loaded and the pad present?)";
                Sleep(500);
                continue;
            }
            std::lock_guard<std::mutex> lk(g_model.mu);
            g_model.status = "device ok";
        }
        DWORD got = 0;
        if (!DeviceIoControl(dev, IOCTL_MACTOUCH_READ_FRAME, nullptr, 0, buf, sizeof buf, &got,
                             nullptr)) {
            DWORD e = GetLastError();
            CloseHandle(dev);
            dev = INVALID_HANDLE_VALUE;
            if (!g_quit) {
                std::lock_guard<std::mutex> lk(g_model.mu);
                char b[128];
                snprintf(b, sizeof b, "READ_FRAME failed err=%lu — reopening", e);
                g_model.status = b;
                Sleep(500);
            }
            prev_t = -1;
            continue;
        }
        int64_t tn = (int64_t)now_ns();
        double dt_ms = prev_t >= 0 ? (double)(tn - prev_t) / 1e6 : 0.0;
        prev_t = tn;
        RawFrame rf[2];
        int nf = decode_report(buf, (int)got, rf, 2);
        if (nf == 0) continue;
        std::lock_guard<std::mutex> lk(g_model.mu);
        g_model.frames++;
        g_model.last_dt_ms = dt_ms;
        for (int i = 0; i < nf; i++) {
            Frame fr = raw_to_frame(rf[i], (uint64_t)tn);
            size_t before = g_model.rec.ops().size();
            g_model.rec.feed_frame(fr);
            const auto& ops = g_model.rec.ops();
            double gsx = (double)g_model.gain_scale * g_res_x;
            double gsy = (double)g_model.gain_scale * g_res_y;
            for (size_t k = before; k < ops.size(); k++) {
                const Op& o = ops[k];
                switch (o.kind) {
                    case Op::Move: {
                        double dx = o.dx, dy = o.dy;
                        if (gsx != 1.0 || gsy != 1.0) {
                            g_model.acc_x += o.dx * gsx;
                            g_model.acc_y += o.dy * gsy;
                            dx = std::trunc(g_model.acc_x);
                            dy = std::trunc(g_model.acc_y);
                            g_model.acc_x -= dx;
                            g_model.acc_y -= dy;
                        }
                        g_model.dot_x += dx;
                        g_model.dot_y += dy;
                        break;
                    }
                    case Op::LDown:
                        g_model.left_down = true;
                        do_click_locked();
                        break;
                    case Op::LUp:
                        g_model.left_down = false;
                        break;
                    case Op::RDown:
                        g_model.right_down = true;
                        do_click_locked();
                        break;
                    case Op::RUp:
                        g_model.right_down = false;
                        break;
                    default:
                        break;
                }
            }
        }
    }
    if (dev != INVALID_HANDLE_VALUE) CloseHandle(dev);
}

// ───────────────────────────── drawing ─────────────────────────────
static HFONT g_font = nullptr, g_font_bold = nullptr;
static HBITMAP g_bmp = nullptr;
static HDC g_memdc = nullptr;
static int g_w = 0, g_h = 0;

static void ensure_backbuffer(HDC dc, int w, int h) {
    if (g_memdc && g_w == w && g_h == h) return;
    if (g_memdc) {
        DeleteDC(g_memdc);
        g_memdc = nullptr;
    }
    if (g_bmp) {
        DeleteObject(g_bmp);
        g_bmp = nullptr;
    }
    g_memdc = CreateCompatibleDC(dc);
    g_bmp = CreateCompatibleBitmap(dc, w, h);
    SelectObject(g_memdc, g_bmp);
    g_w = w;
    g_h = h;
}

static void draw_text(HDC dc, int x, int y, COLORREF col, const char* s, bool bold = false) {
    SelectObject(dc, bold ? g_font_bold : g_font);
    SetTextColor(dc, col);
    SetBkMode(dc, TRANSPARENT);
    TextOutA(dc, x, y, s, (int)strlen(s));
}

static void paint(HDC dc, int w, int h) {
    ensure_backbuffer(dc, w, h);
    HBRUSH black = (HBRUSH)GetStockObject(BLACK_BRUSH);
    RECT rc{0, 0, w, h};
    FillRect(g_memdc, &rc, black);
    HDC m = g_memdc;

    double dot_x, dot_y, tx, ty, tr, live_err, last_err, ldx, ldy, tage, dt_ms;
    bool left_down, right_down, have_target, flash_hit;
    int hits, misses, resyncs;
    std::string flash, status;
    float gs;
    long long frames;
    uint64_t born;
    double flash_left_ms;
    {
        std::lock_guard<std::mutex> lk(g_model.mu);
        double cx, cy;
        os_cursor(&cx, &cy);
        dot_x = g_model.dot_x;
        dot_y = g_model.dot_y;
        g_model.live_err = std::hypot(dot_x - cx, dot_y - cy);
        live_err = g_model.live_err;
        have_target = g_model.target;
        tx = g_model.tx;
        ty = g_model.ty;
        tr = g_model.target_radius;
        born = g_model.target_born;
        tage = have_target ? (double)(now_ns() - born) / 1e9 : -1;
        hits = g_model.hits;
        misses = g_model.misses;
        resyncs = g_model.resyncs;
        last_err = g_model.last_err;
        ldx = g_model.last_dx;
        ldy = g_model.last_dy;
        flash = g_model.flash;
        flash_hit = g_model.flash_hit;
        double fu = (double)(int64_t)(g_model.flash_until - GetTickCount64());
        flash_left_ms = fu;
        left_down = g_model.left_down;
        right_down = g_model.right_down;
        gs = g_model.gain_scale;
        status = g_model.status;
        frames = g_model.frames;
        dt_ms = g_model.last_dt_ms;
    }

    // target: orange disc, white ring, dark centre dot
    if (have_target) {
        HBRUSH ob = CreateSolidBrush(RGB(255, 148, 26));
        HBRUSH oldb = (HBRUSH)SelectObject(m, ob);
        HPEN op = (HPEN)SelectObject(m, GetStockObject(NULL_PEN));
        Ellipse(m, (int)(tx - tr), (int)(ty - tr), (int)(tx + tr), (int)(ty + tr));
        SelectObject(m, oldb);
        DeleteObject(ob);
        HPEN ring = CreatePen(PS_SOLID, 2, RGB(230, 230, 230));
        HBRUSH nb = (HBRUSH)SelectObject(m, GetStockObject(NULL_BRUSH));
        HPEN oldp = (HPEN)SelectObject(m, ring);
        Ellipse(m, (int)(tx - tr - 2), (int)(ty - tr - 2), (int)(tx + tr + 3), (int)(ty + tr + 3));
        SelectObject(m, oldp);
        DeleteObject(ring);
        HBRUSH db = CreateSolidBrush(RGB(20, 20, 20));
        HBRUSH oldb2 = (HBRUSH)SelectObject(m, db);
        Ellipse(m, (int)(tx - 2), (int)(ty - 2), (int)(tx + 3), (int)(ty + 3));
        SelectObject(m, oldb2);
        DeleteObject(db);
        SelectObject(m, op);
        SelectObject(m, nb);
    }

    // predicted dot: white = released, yellow = left held, red = right held
    COLORREF dcol = RGB(255, 255, 255);
    if (right_down) dcol = RGB(255, 38, 38);
    else if (left_down) dcol = RGB(255, 230, 50);
    {
        HBRUSH b = CreateSolidBrush(dcol);
        HBRUSH oldb = (HBRUSH)SelectObject(m, b);
        HPEN oldp = (HPEN)SelectObject(m, GetStockObject(NULL_PEN));
        Ellipse(m, (int)(dot_x - 6), (int)(dot_y - 6), (int)(dot_x + 7), (int)(dot_y + 7));
        SelectObject(m, oldb);
        DeleteObject(b);
        HPEN chp = CreatePen(PS_SOLID, 1, RGB(120, 120, 120));
        oldp = (HPEN)SelectObject(m, chp);
        MoveToEx(m, (int)(dot_x - 16), (int)dot_y, nullptr);
        LineTo(m, (int)(dot_x - 9), (int)dot_y);
        MoveToEx(m, (int)(dot_x + 9), (int)dot_y, nullptr);
        LineTo(m, (int)(dot_x + 16), (int)dot_y);
        MoveToEx(m, (int)dot_x, (int)(dot_y - 16), nullptr);
        LineTo(m, (int)dot_x, (int)(dot_y - 9));
        MoveToEx(m, (int)dot_x, (int)(dot_y + 9), nullptr);
        LineTo(m, (int)dot_x, (int)(dot_y + 16));
        SelectObject(m, oldp);
        DeleteObject(chp);
        SelectObject(m, oldp);
    }

    // HUD
    char line[512];
    int y = 18;
    draw_text(m, 24, y, RGB(255, 255, 255),
              "mactouch verify (windows) — predicted dot from 0x31 trackpad frames (fitted recognizer)");
    y += 24;
    draw_text(m, 24, y, RGB(190, 190, 190),
              "dot: white=up, yellow=left held, red=right held   space=resync   c=real cursor   q=target   [ / ]=gain scale   esc=quit");
    y += 24;
    snprintf(line, sizeof line,
             "err now %6.1f px    last resync %6.1f px (dx %+.0f, dy %+.0f)    resyncs %d    gain scale x%.2f (res %.3f, %.3f)",
             live_err, last_err < 0 ? 0.0 : last_err, ldx, ldy, resyncs, gs, g_res_x, g_res_y);
    draw_text(m, 24, y, RGB(255, 255, 255), line);
    y += 24;
    snprintf(line, sizeof line, "buttons: %s",
             right_down ? "RIGHT held (red)" : (left_down ? "LEFT held (yellow)" : "none (white)"));
    draw_text(m, 24, y, RGB(255, 255, 255), line);
    y += 24;
    if (have_target) {
        snprintf(line, sizeof line,
                 "target active: centre (%.0f, %.0f)  radius %.0f px  age %.2f s    hits %d / misses %d",
                 tx, ty, tr, tage, hits, misses);
    } else {
        snprintf(line, sizeof line, "no target — press q to spawn    hits %d / misses %d", hits,
                 misses);
    }
    draw_text(m, 24, y, RGB(255, 255, 255), line);
    y += 24;
    snprintf(line, sizeof line, "%s   frames %lld  last dt %.1f ms", status.c_str(), frames,
             dt_ms);
    draw_text(m, 24, y, RGB(180, 180, 180), line);

    if (flash_left_ms > 0 && !flash.empty()) {
        COLORREF fc = flash_hit ? RGB(90, 255, 115) : RGB(255, 90, 80);
        SIZE sz;
        SelectObject(m, g_font_bold);
        GetTextExtentPoint32A(m, flash.c_str(), (int)flash.size(), &sz);
        draw_text(m, (w - sz.cx) / 2, 150, fc, flash.c_str(), true);
    }

    BitBlt(dc, 0, 0, w, h, m, 0, 0, SRCCOPY);
}

// ───────────────────────────── window ─────────────────────────────
static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC dc = BeginPaint(hwnd, &ps);
            RECT rc;
            GetClientRect(hwnd, &rc);
            paint(dc, rc.right - rc.left, rc.bottom - rc.top);
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_TIMER:
            InvalidateRect(hwnd, nullptr, FALSE);
            return 0;
        case WM_KEYDOWN:
            switch (wp) {
                case VK_SPACE:
                    do_resync();
                    return 0;
                case 'C': {
                    std::lock_guard<std::mutex> lk(g_model.mu);
                    if (g_model.cursor_hidden) {
                        while (ShowCursor(TRUE) < 0) {
                        }
                    } else {
                        while (ShowCursor(FALSE) >= 0) {
                        }
                    }
                    g_model.cursor_hidden = !g_model.cursor_hidden;
                    return 0;
                }
                case 'Q': {
                    RECT rc;
                    GetClientRect(hwnd, &rc);
                    spawn_target(rc.right - rc.left, rc.bottom - rc.top);
                    return 0;
                }
                case VK_OEM_4:  // [
                    bump_gain(-1);
                    return 0;
                case VK_OEM_6:  // ]
                    bump_gain(+1);
                    return 0;
                case VK_ESCAPE:
                    g_quit = true;
                    DestroyWindow(hwnd);
                    return 0;
            }
            return 0;
        case WM_DESTROY:
            g_quit = true;
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

int main(int argc, char** argv) {
    (void)argc;
    (void)argv;
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    g_qpc_freq = f.QuadPart;
    {
        LARGE_INTEGER c;
        QueryPerformanceCounter(&c);
        g_qpc_start = c.QuadPart;
    }
    SetProcessDPIAware();  // work in physical pixels on the 200 % scaled display
    srand((unsigned)GetTickCount());

    int sw = GetSystemMetrics(SM_CXSCREEN), sh = GetSystemMetrics(SM_CYSCREEN);
    g_res_x = sw / 2048.0;  // pointer gain table fitted on the 2048x1152 Mac display
    g_res_y = sh / 1152.0;
    {
        std::lock_guard<std::mutex> lk(g_model.mu);
        double cx, cy;
        os_cursor(&cx, &cy);
        g_model.dot_x = cx;
        g_model.dot_y = cy;
    }

    g_font = CreateFontA(-18, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                         OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, FF_MODERN,
                         "Consolas");
    g_font_bold = CreateFontA(-30, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                              OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                              FF_MODERN, "Consolas");

    HINSTANCE hi = GetModuleHandleW(nullptr);
    WNDCLASSW wc;
    ZeroMemory(&wc, sizeof wc);
    wc.lpfnWndProc = wnd_proc;
    wc.hInstance = hi;
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.lpszClassName = L"mactouch-verify-wnd";
    wc.style = CS_OWNDC;
    if (!RegisterClassW(&wc)) {
        fprintf(stderr, "RegisterClassW failed\n");
        return 1;
    }
    HWND hwnd = CreateWindowExW(WS_EX_TOPMOST, L"mactouch-verify-wnd", L"mactouch verify",
                                WS_POPUP | WS_VISIBLE, 0, 0, sw, sh, nullptr, nullptr, hi,
                                nullptr);
    if (!hwnd) {
        fprintf(stderr, "CreateWindowExW failed\n");
        return 1;
    }
    ShowWindow(hwnd, SW_SHOW);
    SetForegroundWindow(hwnd);
    SetFocus(hwnd);
    SetTimer(hwnd, 1, 16, nullptr);

    std::thread reader(reader_thread);

    MSG msg;
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    g_quit = true;
    {
        std::lock_guard<std::mutex> lk(g_model.mu);
        if (g_model.cursor_hidden) {
            while (ShowCursor(TRUE) < 0) {
            }
        }
    }
    // The reader is blocked in a blocking ioctl: cancel it and join.
    typedef BOOL(WINAPI * CancelSyncFn)(HANDLE);
    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    auto cancel = (CancelSyncFn)(k32 ? GetProcAddress(k32, "CancelSynchronousIo") : nullptr);
    if (cancel) cancel((HANDLE)reader.native_handle());
    reader.join();
    if (g_font) DeleteObject(g_font);
    if (g_font_bold) DeleteObject(g_font_bold);
    return 0;
}
