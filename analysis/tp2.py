#!/usr/bin/env python3
"""tp2.py — decoder for the Apple Magic Trackpad 2 (Bluetooth) vendor input report.

Layout follows the mainline Linux driver drivers/hid/hid-magicmouse.c (TP2 BT path):

    report id 0x31
    prefix (4 bytes):
        b0 = 0x31                      report id
        b1 = clicks | ts[1:0] << 6     clicks in the low nibble (bit0 = physical click);
                                       bits 6-7 are the two low bits of a device timestamp
        b2 = ts[7:2]
        b3 = ts[17:10]                 (12-bit free-running counter, unit unknown)
    touches (N x 9 bytes, N = (len - 4) / 9, max 15):
        t0  x[7:0]
        t1  x[12:8] | ybits[2:0] << 5
        t2  ybits[10:3]
        t3  ybits[12:11] | state << 6  (state: 0x80 touching, 0xC0 lift/end, 0x00 none)
        t4  touch_major
        t5  touch_minor
        t6  size
        t7  pressure
        t8  id (0-15) | (orientation + 4) << 5

    x = sign_extend_13(xbits)                       (units; 47.575 units / mm)
    y = -sign_extend_13(ybits)                      (units; 44.08 units / mm, up positive)

Other report ids seen from this device family (handled defensively):
    0x02  same touch layout over USB, 12-byte prefix
    0xF7  "double report": b1 = length of first wrapped report, then two back-to-back reports
    0x90  status (battery etc.) — not decoded here

Calibration constants (hid-magicmouse.c TRACKPAD2_*):
    X: min -3678 max 3934   over 160.0 mm
    Y: min -2479 max 2586   over 114.9 mm
"""
import json
import sys

RID_TP2_BT = 0x31
RID_TP2_USB = 0x02
RID_DOUBLE = 0xF7

X_MIN, X_MAX, X_MM = -3678, 3934, 160.0
Y_MIN, Y_MAX, Y_MM = -2479, 2586, 114.9
X_UNITS_PER_MM = (X_MAX - X_MIN) / X_MM      # 47.575
Y_UNITS_PER_MM = (Y_MAX - Y_MIN) / Y_MM      # 44.084

STATE_TOUCH = 0x80
STATE_LIFT = 0xC0


def _sign_extend(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v & (1 << (bits - 1)) else v


def decode_touch(t):
    """Decode one 9-byte touch record -> dict."""
    xbits = t[0] | ((t[1] & 0x1F) << 8)
    ybits = (t[1] >> 5) | (t[2] << 3) | ((t[3] & 0x03) << 11)
    x = _sign_extend(xbits, 13)
    y = -_sign_extend(ybits, 13)
    return {
        "id": t[8] & 0x0F,
        "st": t[3] & 0xC0,
        "x": x,
        "y": y,
        "major": t[4],
        "minor": t[5],
        "size": t[6],
        "press": t[7],
        "orient": (t[8] >> 5) - 4,
        "x_mm": round((x - X_MIN) / X_UNITS_PER_MM, 2),
        "y_mm": round((y - Y_MIN) / Y_UNITS_PER_MM, 2),
        "nx": round((x - X_MIN) / (X_MAX - X_MIN), 4),
        "ny": round((y - Y_MIN) / (Y_MAX - Y_MIN), 4),
    }


def decode_report(data):
    """Decode one raw report (bytes incl. report id) -> list of frame dicts."""
    if isinstance(data, str):
        data = bytes.fromhex(data)
    if not data:
        return []
    rid = data[0]
    if rid == RID_DOUBLE:
        if len(data) < 2:
            return []
        n = data[1]
        return decode_report(data[2:2 + n]) + decode_report(data[2 + n:])
    if rid == RID_TP2_BT:
        prefix = 4
    elif rid == RID_TP2_USB:
        prefix = 12
    else:
        return [{"rid": rid, "raw": data.hex(), "unsupported": True}]
    if len(data) < prefix or (len(data) - prefix) % 9 != 0:
        return [{"rid": rid, "raw": data.hex(), "error": "bad length"}]
    n = (len(data) - prefix) // 9
    b1 = data[1]
    ts = (b1 >> 6) | (data[2] << 2) | (data[3] << 10)
    return [{
        "rid": rid,
        "clicks": b1 & 0x0F,
        "click": b1 & 0x01,
        "clicks_raw": b1,
        "ts": ts,
        "n": n,
        "touches": [decode_touch(data[prefix + i * 9: prefix + i * 9 + 9]) for i in range(n)],
    }]


def load_capture(path):
    """Load a mactouch-capture JSONL -> list of records (dicts)."""
    recs = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line:
                recs.append(json.loads(line))
    return recs


def hid_frames_from_capture(recs):
    """Extract decoded HID frames from capture records (src == 'hid')."""
    out = []
    for r in recs:
        if r.get("src") != "hid":
            continue
        for fr in decode_report(r["hex"]):
            fr = dict(fr)
            fr["t_ns"] = r["t"]
            fr["w_ns"] = r.get("w")
            fr["reg"] = r.get("reg")
            fr["iface"] = r.get("iface")
            out.append(fr)
    return out


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        print("usage: tp2.py <capture.jsonl | reports.jsonl> [--limit N]")
        return
    path = sys.argv[1]
    limit = int(sys.argv[sys.argv.index("--limit") + 1]) if "--limit" in sys.argv else 60
    recs = load_capture(path)
    frames = []
    if recs and "src" in recs[0]:
        frames = hid_frames_from_capture(recs)
    else:
        t = 0
        for r in recs:
            for fr in decode_report(r["hex"]):
                fr = dict(fr)
                fr["t_ns"] = int(r.get("t_ms", t) * 1e6)
                frames.append(fr)
            t = r.get("t_ms", t)
    print(f"{len(frames)} decoded frames from {path}")
    for fr in frames[:limit]:
        touches = " ".join(f"[id{t['id']} st{t['st']:02x} x{t['x']:+5d} y{t['y']:+5d} s{t['size']} p{t['press']}]" for t in fr.get("touches", []))
        print(f"  t={fr['t_ns'] / 1e6:10.1f}ms clicks={fr.get('clicks')} click={fr.get('click')} n={fr.get('n')} {touches}")


if __name__ == "__main__":
    main()
