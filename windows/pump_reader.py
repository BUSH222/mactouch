"""pump_reader.py - read raw 0x31 touch frames from the mactouchpump2 filter's control device.

Usage:  python pump_reader.py [--seconds N] [--out file.jsonl] [--diag] [--device PATH]

Opens \\??\\mactouchpump (NT path; the Win32 \\\\.\\ form is also tried first) and
ReadFile()s frames. Each frame is the raw Bluetooth report as delivered by the pad:
0x31, b1 (clicks + timestamp bits), b2, b3, then N x 9-byte touch records (MAPPING.md §1).
--diag sends IOCTL_MACTOUCH_GET_STATE (0x222000) and prints the driver's counters instead.

Each line written to --out is one frame:
  {"t": s since start, "t_ns": monotonic ns since start, "wall_ns": Unix epoch ns at receipt,
   "raw": "<hex of the report>", "ok": bool, "len": bytes, "clicks": b1&0x0F, "n": touches,
   "touches": [{"id","st","x","y","major","minor","size","press","orient"}, ...]}
Frames are fetched with a blocking IOCTL_MACTOUCH_READ_FRAME (0x222004).
"""
import ctypes as C
from ctypes import wintypes as W
import argparse, json, sys, threading, time, os

k32 = C.WinDLL('kernel32', use_last_error=True)
ntdll = C.WinDLL('ntdll')

class UNICODE_STRING(C.Structure):
    _fields_ = [('Length', W.USHORT), ('MaximumLength', W.USHORT), ('Buffer', W.LPWSTR)]
class OBJECT_ATTRIBUTES(C.Structure):
    _fields_ = [('Length', W.ULONG), ('RootDirectory', W.HANDLE), ('ObjectName', C.POINTER(UNICODE_STRING)),
                ('Attributes', W.ULONG), ('SD', C.c_void_p), ('SQOS', C.c_void_p)]
class IO_STATUS_BLOCK(C.Structure):
    _fields_ = [('Status', C.c_void_p), ('Information', C.c_size_t)]

ntdll.NtCreateFile.restype = C.c_long
k32.ReadFile.argtypes = [W.HANDLE, C.c_void_p, W.DWORD, C.POINTER(W.DWORD), C.c_void_p]
k32.DeviceIoControl.argtypes = [W.HANDLE, W.DWORD, C.c_void_p, W.DWORD, C.c_void_p, W.DWORD, C.POINTER(W.DWORD), C.c_void_p]
k32.CloseHandle.argtypes = [W.HANDLE]

DIAG_FIELDS = ['ModeSwitched', 'ConfigureAttempts', 'LastModeSwitchStatus', 'CntInternal', 'CntDelivered',
               'CntDropped', 'CntDefault', 'CntDeviceControl', 'IoctlCount'] + ['IoctlLog%d' % i for i in range(16)] + \
              ['DetourResult', 'FwdCount', 'FwdFailCount', 'FwdLastStatus', 'TransportSent', 'TransportDone',
               'TransportFailed', 'TransportNonTouch', 'TransportOutstanding', 'ClientIdFirst4',
               'OldDispatchLow', 'NewDispatchLow', 'ForwardSendOk', 'TransportLastStatus', 'CntRead', 'ReadFwdStatus']

def nt_open(name, access=0xC0000000):
    buf = C.create_unicode_buffer(name)
    us = UNICODE_STRING(); us.Buffer = C.cast(buf, W.LPWSTR); us.Length = len(name) * 2; us.MaximumLength = us.Length + 2
    oa = OBJECT_ATTRIBUTES(); oa.Length = C.sizeof(oa); oa.ObjectName = C.pointer(us); oa.Attributes = 0x40
    h = W.HANDLE(); iosb = IO_STATUS_BLOCK()
    st = ntdll.NtCreateFile(C.byref(h), access, C.byref(oa), C.byref(iosb), None, 0, 3, 3, 0, None, 0)
    if st != 0:
        return None, st & 0xffffffff
    return h, 0

def parse(frame):
    b = bytes(frame)
    if len(b) < 4 or b[0] != 0x31:
        return {'ok': False, 'len': len(b), 'hex': b.hex()}
    n = (len(b) - 4) // 9
    d = {'ok': (len(b) - 4) % 9 == 0, 'len': len(b), 'clicks': b[1] & 0x0F, 'n': n, 'touches': []}
    for i in range(n):
        t = b[4 + i * 9: 13 + i * 9]
        xb = t[0] | ((t[1] & 0x1F) << 8)
        yb = (t[1] >> 5) | (t[2] << 3) | ((t[3] & 0x03) << 11)
        s13 = lambda v: v - 0x2000 if v & 0x1000 else v
        d['touches'].append({'id': t[8] & 0x0F, 'st': t[3] & 0xC0, 'x': s13(xb), 'y': -s13(yb),
                             'major': t[4], 'minor': t[5], 'size': t[6], 'press': t[7],
                             'orient': (t[8] >> 5) - 4})
    return d

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--seconds', type=float, default=20.0)
    ap.add_argument('--out', default=None)
    ap.add_argument('--diag', action='store_true')
    ap.add_argument('--device', default=r'\??\mactouchpump2')
    args = ap.parse_args()

    h, st = nt_open(args.device)
    if h is None:
        print('NtCreateFile(%s) failed status=0x%08X (is the mactouchpump filter loaded?)' % (args.device, st)); sys.exit(2)

    if args.diag:
        buf = (C.c_long * 64)()
        got = W.DWORD(0)
        ok = k32.DeviceIoControl(h, 0x222000, None, 0, C.byref(buf), C.sizeof(buf), C.byref(got), None)
        if not ok:
            print('diag ioctl failed err', C.get_last_error()); sys.exit(2)
        v = list(buf)
        for i, name in enumerate(DIAG_FIELDS):
            print('%-22s %d (0x%X)' % (name, v[i], v[i] & 0xffffffff))
        nlog = min(max(v[8], 0), 16)
        print('IoctlLog:', [hex(v[9 + i] & 0xffffffff) for i in range(nlog)])
        k32.CloseHandle(h)
        return

    print('opened', args.device)
    frames = []; stop = threading.Event()
    out = open(args.out, 'w') if args.out else None
    t0_ns = time.perf_counter_ns()
    t0 = time.perf_counter()

    def reader():
        buf = C.create_string_buffer(256)
        hold = C.create_string_buffer(256)   # keep the request buffer alive while pending
        ntdll.NtReadFile.argtypes = [W.HANDLE, W.HANDLE, C.c_void_p, C.c_void_p, C.POINTER(IO_STATUS_BLOCK),
                                     C.c_void_p, W.ULONG, C.c_void_p, C.c_void_p]
        ntdll.NtReadFile.restype = C.c_long
        k32.CreateEventW.restype = W.HANDLE
        k32.WaitForSingleObject.argtypes = [W.HANDLE, W.DWORD]
        k32.WaitForSingleObject.restype = W.DWORD
        ev = k32.CreateEventW(None, False, False, None)
        while not stop.is_set():
            got = W.DWORD(0)
            ok = k32.DeviceIoControl(h, 0x222004, None, 0, buf, 256, C.byref(got), None)  # IOCTL_MACTOUCH_READ_FRAME (blocks)
            if not ok:
                print('READ_FRAME ioctl failed err', C.get_last_error()); break
            raw = buf.raw[:got.value]
            now_mono = time.perf_counter_ns() - t0_ns
            t = now_mono / 1e9
            frames.append(raw)
            d = parse(raw)
            d['t'] = round(t, 6)
            d['t_ns'] = now_mono
            d['wall_ns'] = time.time_ns()
            d['raw'] = raw.hex()
            if out:
                out.write(json.dumps(d) + '\n'); out.flush()
            if len(frames) <= 12 or len(frames) % 50 == 0:
                print('t=%6.3f len=%3d %s' % (t, len(raw), ('rid=%02X clicks=%d n=%d %s' % (
                    raw[0], d.get('clicks', 0), d.get('n', 0),
                    ' '.join('id%d st%02X (%d,%d)' % (c['id'], c['st'], c['x'], c['y']) for c in d.get('touches', []))))
                    if d['ok'] else raw[:16].hex()))

    th = threading.Thread(target=reader, daemon=True); th.start()
    time.sleep(args.seconds)
    stop.set()
    time.sleep(0.2)
    lens = {}
    for f in frames:
        lens[len(f)] = lens.get(len(f), 0) + 1
    ok = sum(1 for f in frames if len(f) >= 4 and f[0] == 0x31)
    print('SUMMARY frames=%d rid31=%d length_histogram=%s' % (len(frames), ok, dict(sorted(lens.items()))))
    if out:
        out.close()
    k32.CloseHandle(h)
    os._exit(0)

if __name__ == '__main__':
    main()
