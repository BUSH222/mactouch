#!/usr/bin/env python3
"""make_pseudo_captures.py — wrap data/synth/reports-*.jsonl as mactouch-capture-shaped files
(src=hid records, 90 Hz timeline) so analyze_capture.py can be exercised on the vectors."""
import glob
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
SYNTH = os.path.join(HERE, "..", "data", "synth")
T0 = 5_000_000_000

for p in sorted(glob.glob(os.path.join(SYNTH, "reports-*.jsonl"))):
    sc = os.path.basename(p)[len("reports-"):-len(".jsonl")]
    out = os.path.join(SYNTH, f"pseudo-capture-{sc}.jsonl")
    reps = [json.loads(l) for l in open(p) if l.strip()]
    with open(out, "w") as f:
        f.write(json.dumps({"src": "meta", "event": "start", "t": T0, "t0": T0, "w": 0,
                            "label": "synth-" + sc, "ver": "1.0.0"}) + "\n")
        f.write(json.dumps({"src": "iface", "t": T0, "pg": 65280, "us": 11, "product": "Magic Trackpad 2 (virtual)",
                            "reg": 123, "open": 0, "isKeyboard": False}) + "\n")
        for r in reps:
            f.write(json.dumps({"src": "hid", "t": T0 + int(r["t_ms"] * 1e6), "w": 0, "reg": 123,
                                "iface": "65280/11", "rid": 0x31, "n": len(r["hex"]) // 2, "hex": r["hex"]}) + "\n")
print("pseudo captures rebuilt")
