#!/usr/bin/env python3
"""export_vectors.py — write windows/vectors.txt (decoder conformance corpus for the C++ probe).

Line format (tab separated):
    scenario  frame_idx  hex  clicks  n  id,st,x,y,orient,size,press,maj,min[;...]
"""
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
SYNTH = os.path.join(HERE, "..", "data", "synth")
OUT = os.path.join(HERE, "..", "windows", "vectors.txt")

os.makedirs(os.path.dirname(OUT), exist_ok=True)
n_lines = 0
with open(OUT, "w") as out:
    for fn in sorted(os.listdir(SYNTH)):
        if not fn.startswith("LABELS-"):
            continue
        sc = fn[len("LABELS-"):-len(".json")]
        lab = json.load(open(os.path.join(SYNTH, fn)))
        reps = [json.loads(l) for l in open(os.path.join(SYNTH, f"reports-{sc}.jsonl")) if l.strip()]
        for i, (rep, fr) in enumerate(zip(reps, lab["frames"])):
            touches = ";".join(
                f"{t['id']},{t['st']},{t['x']},{t['y']},{t['orient']},{t['size']},{t['press']},{t['maj']},{t['min']}"
                for t in fr["f"]
            )
            out.write(f"{sc}\t{i}\t{rep['hex']}\t{fr['clicks']}\t{len(fr['f'])}\t{touches}\n")
            n_lines += 1
print(f"wrote {OUT}: {n_lines} vectors")
