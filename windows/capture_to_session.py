#!/usr/bin/env python3
"""capture_to_session.py — convert a Windows mactouchpump capture into the macOS session
jsonl shape (data/sessions/*.jsonl), so that analysis/export_replay.py, analysis/tp2.py and
analysis/recognizer.py can consume real Windows captures without changes.

Input : a jsonl produced by windows/pump_reader.py (needs the "raw" hex field; the
        "t_ns"/"wall_ns" fields are used for timing when present, otherwise derived from "t").
Output: jsonl records:
  {"src":"meta","event":"start","label":...,"os":"Windows ...","t":0,"t0":0,"ver":"1.0.0"}
  {"src":"hid","t":<ns>,"w":<epoch ns>,"hex":"31...", "reg":0,"iface":"bt"}   raw report bytes
  {"src":"mt","t":<ns>,"w":<epoch ns>,"frame":K,"n":N,"fingers":[...]}        OS-shaped frame
  {"src":"ev","t":<ns>,"type":"ldown"|"lup","x":..,"y":..}                    click edges (b1 bit 0)
  {"src":"note","id":<scenario>,"note":"step_done","t":<ns>}                  one closing scenario

mt finger fields (macOS naming): p = touch id, st = touch state, x/y = normalized 0..1 pad
coordinates (same nx/ny as analysis/tp2.py), z = pressure/256, size = size/256, maj/min =
raw touch_major/minor bytes (*not* millimetres like macOS), ang = orientation angle (radians,
22.5 deg steps), fid = p, hand = 1, fr = frame index.
st mapping (macOS: active class is st in 3,4,5 — see analysis/export_replay.py act()):
    0x80 touching, first frame of the contact -> 3   (begin)
    0x80 touching, continuing                  -> 4   (changed)
    0xC0 lift/end                              -> 5   (end)
    0x40 pre-contact (leading records)         -> 2
    0x00 none / post-lift (zeroed records)     -> 1

Usage: python capture_to_session.py capture.jsonl [-o session.jsonl] [--id NAME]
Then : python analysis/export_replay.py session.jsonl --out-dir windows/replay
"""
import json
import math
import os
import platform
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "analysis"))
import tp2  # noqa: E402


def st_of(state, first_active_frame):
    if state == 0x80:
        return 3 if first_active_frame else 4
    if state == 0xC0:
        return 5
    if state == 0x40:
        return 2
    return 1


def convert(in_path, out_path, scenario):
    frames_in = []
    with open(in_path) as f:
        for line in f:
            line = line.strip()
            if line:
                frames_in.append(json.loads(line))
    if not frames_in:
        raise SystemExit("no frames in " + in_path)

    # time base: "t_ns" if present, else seconds "t" * 1e9
    def t_ns_of(r):
        if "t_ns" in r:
            return int(r["t_ns"])
        return int(round(float(r.get("t", 0.0)) * 1e9))

    def w_of(r):
        return r.get("wall_ns")

    t0 = t_ns_of(frames_in[0])
    out_path = out_path or os.path.splitext(in_path)[0].replace("capture", "session") + ".jsonl"
    with open(out_path, "w") as out:
        def emit(rec):
            out.write(json.dumps(rec, separators=(",", ":"), sort_keys=True) + "\n")

        emit({"src": "meta", "event": "start", "label": os.path.basename(in_path),
              "os": "Windows " + platform.version(), "ver": "1.0.0",
              "sources": {"hid": True, "mt": True, "ev": True, "note": True},
              "t": 0, "t0": 0,
              "t_wall_first_ns": w_of(frames_in[0])})

        prev_active = set()
        prev_click = 0
        frame_idx = 0
        n_out = 0
        for r in frames_in:
            raw_hex = r.get("raw")
            if raw_hex is None:
                raise SystemExit("input frame has no 'raw' field (old reader format): "
                                 "re-capture with the current pump_reader.py")
            t = t_ns_of(r) - t0
            w = w_of(r)
            emit({"src": "hid", "t": t, "w": w, "hex": raw_hex, "reg": 0, "iface": "bt"})
            for fr in tp2.decode_report(raw_hex):
                if fr.get("rid") not in (tp2.RID_TP2_BT, tp2.RID_TP2_USB):
                    continue
                frame_idx += 1
                fingers = []
                cur_active = set()
                for touch in fr.get("touches", []):
                    st = touch["st"]
                    if st == 0x80:
                        cur_active.add(touch["id"])
                    fingers.append({
                        "p": touch["id"],
                        "fid": touch["id"],
                        "hand": 1,
                        "fr": frame_idx,
                        "st": st_of(st, touch["id"] not in prev_active),
                        "x": touch["nx"],
                        "y": touch["ny"],
                        "z": round(touch["press"] / 256.0, 6),
                        "size": round(touch["size"] / 256.0, 6),
                        "maj": touch["major"],
                        "min": touch["minor"],
                        "ang": round(math.radians((touch["orient"] + 4) * 22.5), 6),
                        "state_raw": st,
                    })
                prev_active = cur_active
                rec = {"src": "mt", "t": t, "frame": frame_idx, "n": fr.get("n", len(fingers)),
                       "fingers": fingers}
                if w is not None:
                    rec["w"] = w
                emit(rec)
                n_out += 1
                click = fr.get("click", 0)
                if click and not prev_click:
                    emit({"src": "ev", "t": t, "type": "ldown", "flags": 0, "raw": 1,
                          **({"w": w} if w is not None else {})})
                elif prev_click and not click:
                    emit({"src": "ev", "t": t, "type": "lup", "flags": 0, "raw": 1,
                          **({"w": w} if w is not None else {})})
                prev_click = click

        emit({"src": "note", "id": scenario, "note": "step_done", "reps": 1, "skipped": False,
              "step": 0, "t": t_ns_of(frames_in[-1]) - t0})
    print("%s -> %s : %d frames, %d mt records" % (in_path, out_path, len(frames_in), n_out))


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return
    in_path = args[0]
    out_path = None
    scenario = os.path.splitext(os.path.basename(in_path))[0]
    if "-o" in args:
        out_path = args[args.index("-o") + 1]
    if "--id" in args:
        scenario = args[args.index("--id") + 1]
    convert(in_path, out_path, scenario)


if __name__ == "__main__":
    main()
