#!/usr/bin/env python3
"""analyze_capture.py — read a mactouch-capture JSONL and summarize what happened.

Inputs: records written by capture/mactouch-capture (src = meta | iface | hid | mt | ev | mark | note).
Outputs (stdout): 
  * counts per source / per HID interface+report id
  * touch episodes decoded from raw HID report 0x31 (if the hid stream carries them)
  * macOS ground-truth events (ev) with scroll phases & momentum
  * cross-check: time difference between HID touch lift and macOS click/scroll start, etc.
  * correlation between MT contact frames and ev scroll/click events when both exist

Usage: python3 analyze_capture.py <capture.jsonl> [--episodes] [--ev] [--hid]
"""
import json
import sys
import os
from collections import Counter, defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tp2

NS = 1e9


def fmt_ms(ns):
    return f"{ns / 1e6:.1f}ms"


def episodes_from_hid(frames, gap_ms=250.0, min_fingers=1):
    """Split decoded HID frames into touch episodes separated by >= gap_ms with no fingers down."""
    eps = []
    cur = None
    last_active_t = None
    for fr in frames:
        if "touches" not in fr:
            continue
        down = [t for t in fr["touches"] if t["st"] == tp2.STATE_TOUCH]
        t = fr["t_ns"]
        if down:
            if cur is None or (last_active_t is not None and (t - last_active_t) / 1e6 >= gap_ms):
                if cur is not None:
                    eps.append(cur)
                cur = {"frames": [], "t0": t, "t1": t, "max_fingers": 0, "click_frames": 0,
                       "click_t0": None, "click_t1": None, "ids": set(), "minx": 1e9, "maxx": -1e9,
                       "miny": 1e9, "maxy": -1e9}
            cur["frames"].append(fr)
            cur["t1"] = t
            last_active_t = t
            cur["max_fingers"] = max(cur["max_fingers"], len(down))
            for f in down:
                cur["ids"].add(f["id"])
            # displacement is measured on the centroid: the spread between two fingertips
            # at rest is not motion
            cx = sum(f["x"] for f in down) / len(down)
            cy = sum(f["y"] for f in down) / len(down)
            cur["minx"] = min(cur["minx"], cx); cur["maxx"] = max(cur["maxx"], cx)
            cur["miny"] = min(cur["miny"], cy); cur["maxy"] = max(cur["maxy"], cy)
            if fr.get("click"):
                cur["click_frames"] += 1
                if cur["click_t0"] is None:
                    cur["click_t0"] = t
                cur["click_t1"] = t
        elif cur is not None and last_active_t is not None and (t - last_active_t) / 1e6 >= gap_ms:
            eps.append(cur); cur = None; last_active_t = None
    if cur is not None:
        eps.append(cur)
    return eps


def classify(ep):
    """Rough heuristic label of an episode, used only to line up with the guided-session step."""
    dur = (ep["t1"] - ep["t0"]) / 1e6
    dx = ep["maxx"] - ep["minx"]; dy = ep["maxy"] - ep["miny"]
    move = max(dx, dy)
    clicked = ep["click_frames"] > 0
    n = ep["max_fingers"]
    if move < 60 and dur < 300 and not clicked:
        return {1: "tap1", 2: "tap2(right-click)", 3: "tap3", 4: "tap4"}.get(n, f"tap{n}")
    if move < 60 and clicked:
        return f"click{n}"
    if not clicked and move >= 60:
        if n == 1:
            return "move1_or_tapdrag1"
        return f"scroll{n}_or_tapdrag{n}"
    if clicked and move >= 60:
        return f"click{n}_drag"
    return "?"


def main():
    if len(sys.argv) < 2:
        print(__doc__); return
    path = sys.argv[1]
    recs = tp2.load_capture(path)
    src = Counter(r["src"] for r in recs)
    print(f"file: {path}")
    print(f"records: {len(recs)}  by src: {dict(src)}")
    meta = [r for r in recs if r["src"] == "meta"]
    t0 = next((r.get("t0") for r in meta if r.get("event") == "start"), None)
    if t0:
        t1 = max(r["t"] for r in recs)
        print(f"duration: {(t1 - t0) / NS:.2f}s  label={next((r.get('label') for r in meta if r.get('event') == 'start'), '')}")
    hid = [r for r in recs if r["src"] == "hid"]
    if hid:
        print("\nHID reports by (iface, report id):")
        for (iface, rid), c in sorted(Counter((r.get("iface"), r.get("rid")) for r in hid).items(), key=lambda kv: -kv[1]):
            print(f"  iface {iface}: report 0x{rid:02x} x{c}")
        frames = [f for f in tp2.hid_frames_from_capture(recs) if f.get("rid") in (tp2.RID_TP2_BT, tp2.RID_TP2_USB)]
        print(f"decoded touch frames: {len(frames)}")
        if frames:
            eps = episodes_from_hid(frames)
            print(f"touch episodes: {len(eps)}")
            for i, ep in enumerate(eps):
                dur = (ep["t1"] - ep["t0"]) / 1e6
                dx = ep["maxx"] - ep["minx"]; dy = ep["maxy"] - ep["miny"]
                click_ms = (ep["click_t1"] - ep["click_t0"]) / 1e6 if ep["click_t0"] is not None else 0
                print(f"  #{i:02d} t={(ep['t0'] - t0) / 1e6:8.0f}ms dur={dur:6.0f}ms n={ep['max_fingers']} "
                      f"ids={sorted(ep['ids'])} centroid move=({dx} = {dx / 47.575:.1f}mm, {dy} = {dy / 44.084:.1f}mm) "
                      f"click={'yes' if ep['click_frames'] else 'no'}{f' {click_ms:.0f}ms' if click_ms else ''}  ~ {classify(ep)}")
        n_unsupported = sum(1 for f in tp2.hid_frames_from_capture(recs) if f.get("unsupported"))
        if n_unsupported:
            print(f"  (non-touch reports: {n_unsupported} -> "
                  + str(Counter(f['rid'] for f in tp2.hid_frames_from_capture(recs) if f.get('unsupported'))))
    mt = [r for r in recs if r["src"] == "mt"]
    if mt:
        print(f"\nMT frames: {len(mt)}  fingers per frame max={max(r['n'] for r in mt)}")
        t_first = mt[0]["t"]; t_last = mt[-1]["t"]
        print(f"  time span: {(t_first - t0) / 1e6:.0f}ms .. {(t_last - t0) / 1e6:.0f}ms")
        for r in mt[:3]:
            print("  sample:", {k: v for k, v in r.items() if k not in ("w", "ts")})
    ev = [r for r in recs if r["src"] == "ev"]
    if ev:
        print(f"\nev (CGEventTap ground truth): {len(ev)} events  {dict(Counter(e['type'] for e in ev))}")
        scrolls = [e for e in ev if e["raw"] == 22]
        if scrolls:
            print("  scroll events (t ms | dAxis1 ptAxis1 fixAxis1 cont phase mom):")
            for e in scrolls[:40]:
                print(f"   {(e['t'] - t0) / 1e6:9.1f} | {e['dAxis1']:4d} {e['ptAxis1']:8.2f} {e['fixAxis1']:8.2f} "
                      f"c={e['cont']} ph={e['phase']} mom={e['mom']}")
            phases = [(e["phase"], e["mom"]) for e in scrolls]
            print("  phase/momentum pairs seen:", dict(Counter(phases)))
        clicks = [e for e in ev if e["type"] in ("ldown", "lup", "rdown", "rup")]
        for e in clicks[:20]:
            print(f"   {(e['t'] - t0) / 1e6:9.1f} {e['type']:5s} btn={e.get('btn')} click={e.get('click')} at ({e.get('x')},{e.get('y')})")
    marks = [r for r in recs if r["src"] == "mark"]
    notes = [r for r in recs if r["src"] == "note"]
    if marks or notes:
        print(f"\nmarks: {len(marks)}  notes: {len(notes)}")
        for r in (marks + notes)[:30]:
            print("  ", {k: v for k, v in r.items() if k not in ("w",)})


if __name__ == "__main__":
    main()
