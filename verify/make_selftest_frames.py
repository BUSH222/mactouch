#!/usr/bin/env python3
"""make_selftest_frames.py — build verify/selftest_frames.txt from data/synth/reports-*.jsonl and
print the Python reference's expected totals (dx, dy, moves, presses) per scenario, so the Swift
recognizer port can be checked:  ./mactouch-verify --selftest verify/selftest_frames.txt
"""
import json
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
sys.path.insert(0, os.path.join(ROOT, "analysis"))
import tp2
import recognizer

SYNTH = os.path.join(ROOT, "data", "synth")
OUT = os.path.join(ROOT, "verify", "selftest_frames.txt")

scenarios = sorted(f[len("reports-"):-len(".jsonl")] for f in os.listdir(SYNTH) if f.startswith("reports-"))
lines, expected = [], {}
for sc in scenarios:
    frames = []
    for line in open(os.path.join(SYNTH, f"reports-{sc}.jsonl")):
        r = json.loads(line)
        for fr in tp2.decode_report(r["hex"]):
            fr = dict(fr)
            fr["t_ns"] = int(r["t_ms"] * 1e6)
            frames.append(fr)
    ops = recognizer.run_frames(frames)
    mv = [o for o in ops if o["op"] == "move"]
    pr = [o for o in ops if o["op"] in ("ldown", "rdown")]
    expected[sc] = (sum(o["dx"] for o in mv), sum(o["dy"] for o in mv), len(mv), len(pr))
    for fr in frames:
        ts = [t for t in fr["touches"] if t["st"] == 0x80]
        rest = ";".join(f"{t['id']},{t['x_mm']},{t['y_mm']}" for t in ts)
        lines.append(f"{sc}\t{fr['t_ns'] / 1e6:.3f}\t{fr['click']}\t{rest}")

with open(OUT, "w") as f:
    f.write("\n".join(lines) + "\n")
print(f"wrote {OUT}: {len(lines)} frames, {len(scenarios)} scenarios")
print("expected (scenario: dx dy moves presses):")
for sc in scenarios:
    print(f"  {sc:18s} {expected[sc]}")
