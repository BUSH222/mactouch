#!/usr/bin/env python3
"""export_replay.py — export a macOS capture (MT frames + click state + step windows) into the
plain-text "replay" format used to validate the Windows (C++) port of the recognizer offline.

Outputs (in windows/replay/):
  <name>.frames.tsv   scenario <TAB> t_ms <TAB> click <TAB> id,x_mm,y_mm;id,x_mm,y_mm...
  <name>.expected.csv scenario,dx,dy,nmove,npress,nvscroll,vsum,nhscroll,hsum
                      (sums over the scenario with a fresh analysis/recognizer.py Recognizer;
                       scenario = guide step id from the capture's step_done notes)

Scenario change = fresh recognizer, exactly like the selftest in verify/mactouch_verify.swift.

Usage: python3 analysis/export_replay.py data/sessions/<capture>.jsonl [--out-dir windows/replay]
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import recognizer


def act(f):
    return f["st"] in (3, 4, 5)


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


def export(path, out_dir):
    recs = [json.loads(l) for l in open(path) if l.strip()]
    mt = [r for r in recs if r["src"] == "mt"]
    ev = [r for r in recs if r["src"] == "ev"]
    notes = [r for r in recs if r["src"] == "note"]
    iv = click_intervals(ev)

    def click_in(t):
        return any(a <= t <= b for a, b in iv)

    # step windows: (id, start, end); first starts at the first MT frame
    wins, prev = [], mt[0]["t"]
    for n in notes:
        if n.get("note") == "step_done":
            wins.append((n["id"], prev, n["t"]))
            prev = n["t"]
    t0 = mt[0]["t"]

    os.makedirs(out_dir, exist_ok=True)
    name = os.path.basename(path).rsplit(".", 1)[0]
    rows, expected = [], []
    for sid, a, b in wins:
        fr = [r for r in mt if a < r["t"] <= b]
        if not fr:
            continue
        frames = []
        for r in fr:
            ts = [f for f in r["fingers"] if act(f)]
            frames.append({"t_ns": r["t"] - t0, "click": click_in(r["t"]),
                           "touches": [{"id": f["p"], "st": 0x80, "x_mm": f["x"] * 160.0,
                                        "y_mm": f["y"] * 114.9} for f in ts]})
            rows.append("%s\t%.6f\t%d\t%s" % (sid, (r["t"] - t0) / 1e6, 1 if click_in(r["t"]) else 0,
                                              ";".join("%d,%.17g,%.17g" % (f["p"], f["x"] * 160.0, f["y"] * 114.9)
                                                       for f in ts)))
        ops = recognizer.run_frames(frames)
        mv = [o for o in ops if o["op"] == "move"]
        vs = [o for o in ops if o["op"] == "vscroll"]
        hs = [o for o in ops if o["op"] == "hscroll"]
        pr = [o for o in ops if o["op"] in ("ldown", "rdown")]
        expected.append("%s,%d,%d,%d,%d,%d,%d,%d,%d" % (
            sid, sum(o["dx"] for o in mv), sum(o["dy"] for o in mv), len(mv), len(pr),
            len(vs), sum(o["d"] for o in vs), len(hs), sum(o["d"] for o in hs)))
    with open(os.path.join(out_dir, name + ".frames.tsv"), "w") as f:
        f.write("\n".join(rows) + "\n")
    with open(os.path.join(out_dir, name + ".expected.csv"), "w") as f:
        f.write("scenario,dx,dy,nmove,npress,nvscroll,vsum,nhscroll,hsum\n")
        f.write("\n".join(expected) + "\n")
    print(f"{name}: {len(rows)} frames, {len(expected)} scenarios -> {out_dir}")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(0)
    out = "windows/replay"
    if "--out-dir" in sys.argv:
        out = sys.argv[sys.argv.index("--out-dir") + 1]
    export(sys.argv[1], out)
