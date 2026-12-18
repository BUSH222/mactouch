#!/usr/bin/env python3
"""analyze_ambiguous.py — read a --guide-ambiguous capture and print, for every step, the phases
between finger landing / lifting events:

    phase [t0..t1 s]   fingers down with their displacement (mm on the pad, MT axes: +x right,
                       +y toward the top edge of the pad)
                       cursor displacement in screen px from the ev stream (CGEvent x,y: +x right,
                       +y down) and the recognizer's emitted pointer px
                       "→ fN" = the finger whose displacement the cursor followed best

Usage: python3 analysis/analyze_ambiguous.py <capture.jsonl> [--step a01] [--all]
"""
import json
import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import recognizer

PAD_W, PAD_H = 160.0, 114.9
CURSOR_TYPES = ("move", "ldrag", "rdrag")


def load(path):
    recs = []
    for line in open(path):
        line = line.strip()
        if line:
            try:
                recs.append(json.loads(line))
            except Exception:
                pass
    return recs


def click_intervals(ev):
    iv = []
    start = None
    for e in ev:
        if e["type"] in ("ldown", "rdown"):
            if start is None:
                start = e["t"]
        elif e["type"] in ("lup", "rup"):
            if start is not None:
                iv.append((start, e["t"]))
                start = None
    return iv


def click_at(t, iv):
    for a, b in iv:
        if a <= t <= b:
            return True
    return False


def active(f):
    return f["st"] in (3, 4, 5)


def fmt_dmm(d):
    return f"({d[0]:+5.1f},{d[1]:+5.1f})"


def analyze(path, only=None, show_all=False):
    recs = load(path)
    mt = [r for r in recs if r["src"] == "mt"]
    ev = [r for r in recs if r["src"] == "ev"]
    notes = [r for r in recs if r["src"] == "note"]
    if not mt:
        print("no mt records in this capture")
        return
    t_start = mt[0]["t"]
    windows = []
    prev = t_start
    for n in notes:
        if n.get("note") == "step_done":
            windows.append((n["id"], prev, n["t"]))
            prev = n["t"]
    clk = click_intervals(ev)
    print(f"{os.path.basename(path)}: {len(mt)} mt frames, {len(ev)} ev events, {len(windows)} steps")
    for (sid, a, b) in windows:
        if only and not sid.startswith(only):
            continue
        fm = [r for r in mt if a < r["t"] <= b]
        fe = [r for r in ev if a < r["t"] <= b and r["type"] in CURSOR_TYPES + ("ldown", "rdown", "lup", "rup", "scroll")]
        if not fm:
            print(f"\n══ {sid}: (no MT frames)")
            continue
        # recognizer on this window
        frames = []
        for r in fm:
            fr = {"t_ns": r["t"], "click": click_at(r["t"], clk),
                  "touches": [{"id": f["p"], "st": 0x80, "x_mm": f["x"] * PAD_W, "y_mm": f["y"] * PAD_H}
                              for f in r["fingers"] if active(f)]}
            frames.append(fr)
        ops = recognizer.run_frames(frames)
        t_first = fm[0]["t"]

        def ops_in(t0, t1):
            lo = t0 - t_first
            hi = t1 - t_first
            o = [x for x in ops if lo <= x["t_ms"] * 1e6 < hi]
            dx = sum(x.get("dx", 0) for x in o if x["op"] == "move")
            dy = sum(x.get("dy", 0) for x in o if x["op"] == "move")
            kinds = {}
            for x in o:
                kinds[x["op"]] = kinds.get(x["op"], 0) + 1
            big = max([abs(x.get("dx", 0)) + abs(x.get("dy", 0)) for x in o if x["op"] == "move"] or [0])
            return dx, dy, kinds, big

        # contact episodes inside the window
        eps = []
        cur = None
        last_t = None
        for r in fm:
            ds = [f for f in r["fingers"] if active(f)]
            if ds:
                if cur is None or (last_t is not None and (r["t"] - last_t) > 400e6):
                    cur = []
                    eps.append(cur)
                cur.append(r)
                last_t = r["t"]
        print(f"\n══ {sid}  (window {(b - a) / 1e9:.1f} s, {len(eps)} contact(s))")
        for ci, ep in enumerate(eps):
            ta, tb = ep[0]["t"], ep[-1]["t"]
            print(f"  contact {ci + 1}: {(ta - a) / 1e9:6.2f} .. {(tb - a) / 1e9:6.2f} s")
            # phases = constant set of finger ids
            phases = []
            for r in ep:
                ids = tuple(sorted(f["p"] for f in r["fingers"] if active(f)))
                if not phases or phases[-1]["ids"] != ids:
                    phases.append({"ids": ids, "t0": r["t"], "t1": r["t"], "f0": {}, "f1": {}, "fr0": r, "fr1": r})
                ph = phases[-1]
                ph["t1"] = r["t"]
                ph["fr1"] = r
                for f in r["fingers"]:
                    if active(f):
                        p = (f["x"] * PAD_W, f["y"] * PAD_H)
                        ph["f0"].setdefault(f["p"], p)
                        ph["f1"][f["p"]] = p
            for ph in phases:
                t0, t1 = ph["t0"], ph["t1"]
                t1e = ph["t1"] + 1  # include ops at t1
                dd = {i: (ph["f1"][i][0] - ph["f0"][i][0], ph["f1"][i][1] - ph["f0"][i][1]) for i in ph["ids"] if i in ph["f0"] and i in ph["f1"]}
                # cursor displacement from ev in the phase [t0, t1 + one frame]
                cur_ev = [e for e in fe if e["type"] in CURSOR_TYPES and t0 <= e["t"] <= max(t1, t0 + 25e6)]
                if len(cur_ev) >= 2:
                    cdx = cur_ev[-1]["x"] - cur_ev[0]["x"]
                    cdy = cur_ev[-1]["y"] - cur_ev[0]["y"]
                elif cur_ev:
                    cdx = cdy = 0.0
                else:
                    cdx = cdy = None
                rdx, rdy, kinds, big = ops_in(t0, t1e)
                # best matching finger: cosine of (dd.x, -dd.y) [to screen convention] with cursor delta
                best = ""
                if cdx is not None and math.hypot(cdx, cdy) > 4:
                    bb = (-2, None, None)
                    for i, d in dd.items():
                        vx, vy = d[0], -d[1]
                        nv = math.hypot(vx, vy)
                        nc = math.hypot(cdx, cdy)
                        if nv < 0.3:
                            continue
                        cos = (vx * cdx + vy * cdy) / (nv * nc)
                        if cos > bb[0]:
                            bb = (cos, i, nc / nv)
                    if bb[1] is not None and bb[0] > 0.6:
                        best = f"→ f{bb[1]}  (g≈{bb[2]:.1f} px/mm, cos {bb[0]:.2f})"
                curtxt = "cursor n/a" if cdx is None else f"cursor Δ({cdx:+5.0f},{cdy:+5.0f}) px"
                top_i = max(ph["ids"], key=lambda i: ph["f1"].get(i, (0, -1))[1]) if ph["ids"] else None
                ftxt = " ".join(f"f{i}{'*' if i == top_i else ''} Δ{fmt_dmm(dd[i])}mm" for i in ph["ids"] if i in dd)
                print(f"    [{(t0 - a) / 1e9:6.2f}..{(t1 - a) / 1e9:6.2f} s] {ftxt:<44s} {curtxt:<24s} rec Δ({rdx:+4d},{rdy:+4d}) "
                      f"maxstep {big:3d} {kinds if kinds else ''} {best}")
        # window-level summary
        allcur = [e for e in fe if e["type"] in CURSOR_TYPES]
        tot = ops_in(ta, tb + 1)
        if len(allcur) >= 2:
            print(f"    window totals: cursor Δ({allcur[-1]['x'] - allcur[0]['x']:+.0f},{allcur[-1]['y'] - allcur[0]['y']:+.0f}) px   "
                  f"rec Δ({tot[0]:+d},{tot[1]:+d}) px   scroll ops {tot[2].get('vscroll', 0) + tot[2].get('hscroll', 0)}")
        if show_all:
            for x in ops:
                if x["op"] != "move" or abs(x.get("dx", 0)) + abs(x.get("dy", 0)) > 6:
                    print("       op:", x)


def main():
    args = [a for a in sys.argv[1:]]
    if not args:
        print(__doc__)
        return 1
    path = args[0]
    only = None
    if "--step" in args:
        only = args[args.index("--step") + 1]
    analyze(path, only=only, show_all="--all" in args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
