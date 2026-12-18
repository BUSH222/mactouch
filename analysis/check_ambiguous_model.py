#!/usr/bin/env python3
"""check_ambiguous_model.py — validate the pointer/scroll model (MAPPING.md §3.1.2) on a capture.

1) Candidate-driver comparison: over 100 ms bins in which the candidate fingers' motions are
   distinguishable (their predicted cursor deltas differ by > 4 px), predict the cursor delta
   from each candidate finger using the fitted gain table and compare with the real ev cursor
   (move/ldrag/rdrag events). Lower error = the model macOS actually follows.
      candidates: topmost(y), lowest(y), oldest, newest, leftmost(x), rightmost(x)
2) End-to-end: run analysis/recognizer.py on the MT frames (+ click state from ev) and compare
   its emitted pointer deltas with the real cursor per 100 ms bin.

Usage: python3 analysis/check_ambiguous_model.py <capture.jsonl>
"""
import bisect
import json
import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import recognizer

GAIN_TAB = [(7.5, 3.61), (22.5, 4.75), (40.0, 5.61), (65.0, 6.84), (100.0, 8.17),
            (150.0, 11.77), (225.0, 15.78), (335.0, 21.31), (500.0, 26.02)]


def gain(v):
    if v <= GAIN_TAB[0][0]:
        return GAIN_TAB[0][1]
    if v >= GAIN_TAB[-1][0]:
        return GAIN_TAB[-1][1]
    for (v0, g0), (v1, g1) in zip(GAIN_TAB, GAIN_TAB[1:]):
        if v0 <= v <= v1:
            w = (math.log(v) - math.log(v0)) / (math.log(v1) - math.log(v0))
            return math.exp(math.log(g0) + w * (math.log(g1) - math.log(g0)))
    return GAIN_TAB[-1][1]


def act(f):
    return f["st"] in (3, 4, 5)


def load(path):
    recs = [json.loads(l) for l in open(path) if l.strip()]
    return [r for r in recs if r["src"] == "mt"], [r for r in recs if r["src"] == "ev"]


def click_intervals(ev):
    iv, state, start = [], False, None
    for e in ev:
        if e["type"] in ("ldown", "rdown"):
            if not state:
                start = e["t"]
                state = True
        elif e["type"] in ("lup", "rup"):
            if state:
                iv.append((start, e["t"]))
                state = False
    return iv


def candidates(mt, ev, skip_edges=True, W=2048, H=1152, margin=12):
    series = {}
    for r in mt:
        for f in r["fingers"]:
            if act(f):
                series.setdefault(f["p"], []).append((r["t"], f["x"] * 160.0, f["y"] * 114.9))
    ts = {k: [q[0] for q in v] for k, v in series.items()}

    def posat(pid, t):
        s = series[pid]
        k = bisect.bisect_left(ts[pid], t)
        cand = [s[j] for j in (k - 1, k) if 0 <= j < len(s)]
        if not cand:
            return None
        q = min(cand, key=lambda q: abs(q[0] - t))
        return q if abs(q[0] - t) <= 25e6 else None

    def born(pid, t):
        s = series[pid]
        j = bisect.bisect_left(ts[pid], t)
        while j > 0 and s[j][0] - s[j - 1][0] < 300e6:
            j -= 1
        return s[j][0]

    moves = [e for e in ev if e["type"] in ("move", "ldrag", "rdrag")]
    errs = {}
    n = 0
    for k in range(0, len(moves) - 6, 3):
        e0, e1 = moves[k], moves[k + 6]
        dt = (e1["t"] - e0["t"]) / 1e9
        if dt <= 0 or dt > 0.5:
            continue
        cdx, cdy = e1["x"] - e0["x"], e1["y"] - e0["y"]
        if math.hypot(cdx, cdy) < 4:
            continue
        if skip_edges and any(x <= margin or x >= W - margin or y <= margin or y >= H - margin
                              for x, y in ((e0["x"], e0["y"]), (e1["x"], e1["y"]))):
            continue
        cand = []
        for pid in series:
            p0, p1 = posat(pid, e0["t"]), posat(pid, e1["t"])
            if p0 and p1:
                cand.append((pid, p0, p1))
        if len(cand) < 2:
            continue
        pred = {}
        for c in cand:
            dx, dy = c[2][1] - c[1][1], -(c[2][2] - c[1][2])
            g = gain(math.hypot(dx, dy) / dt)
            pred[c[0]] = (g * dx, g * dy)
        if max(abs(pred[a][0] - pred[b][0]) + abs(pred[a][1] - pred[b][1])
               for a in pred for b in pred) < 4:
            continue                       # candidates not distinguishable on this bin
        models = {
            "topmost(y)": max(cand, key=lambda c: c[1][2]),
            "lowest(y)": min(cand, key=lambda c: c[1][2]),
            "oldest": min(cand, key=lambda c: born(c[0], e0["t"])),
            "newest": max(cand, key=lambda c: born(c[0], e0["t"])),
            "leftmost(x)": min(cand, key=lambda c: c[1][1]),
            "rightmost(x)": max(cand, key=lambda c: c[1][1]),
        }
        for nm, c in models.items():
            px, py = pred[c[0]]
            errs.setdefault(nm, []).append(math.hypot(px - cdx, py - cdy))
        n += 1
    print(f"1) candidate drivers: {n} distinguishable bins (100 ms, > 4 px of cursor movement)")
    for nm, v in sorted(errs.items(), key=lambda kv: sum(kv[1]) / len(kv[1])):
        v.sort()
        print(f"   {nm:13s} mean {sum(v) / len(v):6.1f} px   median {v[len(v) // 2]:6.1f}")
    return n


def end_to_end(mt, ev):
    iv = click_intervals(ev)

    def click_in(t):
        return any(a <= t <= b for a, b in iv)

    frames = [{"t_ns": r["t"], "click": click_in(r["t"]),
               "touches": [{"id": f["p"], "st": 0x80, "x_mm": f["x"] * 160.0, "y_mm": f["y"] * 114.9}
                           for f in r["fingers"] if act(f)]} for r in mt]
    ops = recognizer.run_frames(frames)
    t0 = mt[0]["t"]
    pred = {}
    for o in ops:
        if o["op"] == "move":
            b = int(t0 + o["t_ms"] * 1e6) // 100_000_000
            a = pred.setdefault(b, [0, 0])
            a[0] += o["dx"]
            a[1] += o["dy"]
    cur = {}
    for e in ev:
        if e["type"] in ("move", "ldrag", "rdrag"):
            cur.setdefault(e["t"] // 100_000_000, []).append((e["x"], e["y"]))
    errs = []
    for b, pts in cur.items():
        if len(pts) >= 2:
            dx, dy = pts[-1][0] - pts[0][0], pts[-1][1] - pts[0][1]
            px, py = pred.get(b, [0, 0])
            errs.append(math.hypot(px - dx, py - dy))
    errs.sort()
    n = len(errs)
    print(f"2) recognizer vs real cursor: {n} bins with cursor motion; mean |err| {sum(errs) / n:5.1f} px; "
          f"median {errs[n // 2]:5.1f}; p90 {errs[int(0.9 * n)]:5.1f}; > 25 px: {sum(1 for e in errs if e > 25)}")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(0)
    mt, ev = load(sys.argv[1])
    candidates(mt, ev)
    end_to_end(mt, ev)
