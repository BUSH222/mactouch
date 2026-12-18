#!/usr/bin/env python3
"""validate_synth.py — round-trip check: encoder (virtual_tp2.swift) -> hex -> decoder (tp2.py).

Reads data/synth/LABELS-<scenario>.json + reports-<scenario>.jsonl for every scenario,
decodes each hex report and asserts that clicks and every touch field equal the values
the generator intended. This is the conformance test for the report layout used by the
Windows implementation: any decoder that passes this on the same vectors agrees with the
Python decoder bit for bit.
"""
import glob
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tp2

SYNTH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", "synth")
FIELDS = [("id", "id"), ("st", "st"), ("x", "x"), ("y", "y"), ("major", "maj"), ("minor", "min"),
          ("size", "size"), ("press", "press"), ("orient", "orient")]


def check(scenario):
    lab = json.load(open(os.path.join(SYNTH, f"LABELS-{scenario}.json")))
    reps = [json.loads(l) for l in open(os.path.join(SYNTH, f"reports-{scenario}.jsonl")) if l.strip()]
    frames = lab["frames"]
    errs = []
    if len(reps) != len(frames):
        errs.append(f"count mismatch: reports={len(reps)} labels={len(frames)}")
    max_dt = 0
    for i, (rep, fr) in enumerate(zip(reps, frames)):
        got = tp2.decode_report(rep["hex"])[0]
        if got.get("clicks") != fr["clicks"]:
            errs.append(f"frame {i}: clicks {got.get('clicks')} != {fr['clicks']}")
        if got.get("n") != len(fr["f"]):
            errs.append(f"frame {i}: n {got.get('n')} != {len(fr['f'])}")
            continue
        for j, (g, e) in enumerate(zip(got["touches"], fr["f"])):
            for gf, ef in FIELDS:
                if g[gf] != e[ef]:
                    errs.append(f"frame {i} touch {j}: {gf} {g[gf]} != {e[ef]}")
        max_dt = max(max_dt, abs(rep["t_ms"] - fr["t_ms"]))
    return len(frames), errs, max_dt


def main():
    scenarios = sorted(
        os.path.basename(p)[len("LABELS-"):-len(".json")]
        for p in glob.glob(os.path.join(SYNTH, "LABELS-*.json"))
    )
    all_ok = True
    total = 0
    lines = []
    for sc in scenarios:
        n, errs, max_dt = check(sc)
        total += n
        ok = not errs
        all_ok &= ok
        line = f"{sc:18s} frames={n:4d} max|dt_ms|={max_dt:2d}  {'OK' if ok else 'FAIL'}"
        lines.append(line)
        print(line)
        for e in errs[:10]:
            print("   ", e)
    print(f"TOTAL: {len(scenarios)} scenarios, {total} frames, {'ALL OK' if all_ok else 'FAILURES'}")
    with open(os.path.join(SYNTH, "VALIDATION.txt"), "w") as f:
        f.write("\n".join(lines) + f"\nTOTAL: {len(scenarios)} scenarios, {total} frames, {'ALL OK' if all_ok else 'FAILURES'}\n")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
