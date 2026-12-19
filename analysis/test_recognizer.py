#!/usr/bin/env python3
"""test_recognizer.py — run analysis/recognizer.py over the scripted vectors and assert the
expected abstract output stream for each scenario.

Two passes:
  * default config — tap_to_click=False: the target configuration (this Mac has Tap to click
    OFF and the user does not want tap gestures). Tap attempts must produce NOTHING; two-finger
    hold-drag without a click must SCROLL (verified on macOS in the 2026-12-17 session).
  * tap_to_click=True — the optional tap-enabled variant: taps / tap-hold-drags produce clicks.

Usage: python3 analysis/test_recognizer.py [-v]
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import tp2
import recognizer

SYNTH = os.path.join(HERE, "..", "data", "synth")
TAP_SCENARIOS = ("tap1", "tap2", "left_drag_tap", "right_drag_tap")


def load_frames(scenario):
    frames = []
    for line in open(os.path.join(SYNTH, f"reports-{scenario}.jsonl")):
        r = json.loads(line)
        for fr in tp2.decode_report(r["hex"]):
            fr = dict(fr)
            fr["t_ns"] = int(r["t_ms"] * 1e6)
            frames.append(fr)
    return frames


def pairs(ops, down, up):
    out, cur = [], None
    for o in ops:
        if o["op"] == down:
            cur = o
        elif o["op"] == up and cur is not None:
            out.append((cur, o)); cur = None
    return out


def kinds(ops, names):
    return [o["op"] for o in ops if o["op"] in names]


def check(sc, ops):
    """default config (tap_to_click=False). Return list of failure strings."""
    errs = []
    names = [o["op"] for o in ops]
    moves = [o for o in ops if o["op"] == "move"]
    vs = [o for o in ops if o["op"] == "vscroll"]
    hs = [o for o in ops if o["op"] == "hscroll"]
    L = pairs(ops, "ldown", "lup")
    R = pairs(ops, "rdown", "rup")
    BTN = ("ldown", "rdown", "lup", "rup")
    if sc == "idle":
        if ops: errs.append(f"expected silence, got {names}")
    elif sc == "move1":
        if len(moves) < 100: errs.append(f"expected many moves, got {len(moves)}")
        if kinds(ops, BTN + ("vscroll", "hscroll")): errs.append(f"unexpected ops {names[:10]}")
    elif sc == "tap1":
        if ops: errs.append(f"tap-to-click OFF: single-finger taps must be silent, got {names[:10]}")
    elif sc == "tap2":
        if ops: errs.append(f"tap-to-click OFF: two-finger taps must be silent, got {names[:10]}")
    elif sc == "click1":
        if len(L) != 2: errs.append(f"expected 2 left clicks, got {len(L)}")
        for d, u in L:
            # right_click_delay_ms=200 defers a click pressed with one just-landed finger: the
            # vector presses 100 ms (and 111 ms) after the finger landed, so LDown appears at
            # the deadline (t_land+200) and the hold shows shorter than the recorded click
            if not (30 <= u["t_ms"] - d["t_ms"] <= 220): errs.append(f"click hold {u['t_ms'] - d['t_ms']:.0f}ms outside 30-220")
        if moves or vs: errs.append("unexpected moves/scroll")
    elif sc == "click1_drag":
        if len(L) != 1: errs.append(f"expected 1 left drag, got {len(L)}")
        else:
            d, u = L[0]
            mv = [m for m in moves if d["t_ms"] <= m["t_ms"] <= u["t_ms"]]
            if len(mv) < 20: errs.append(f"expected >=20 moves inside drag, got {len(mv)}")
        if R or vs: errs.append("unexpected right/scroll")
    elif sc == "click2":
        if len(R) != 2: errs.append(f"expected 2 right clicks (two-finger physical), got {len(R)}")
        for d, u in R:
            if not (100 <= u["t_ms"] - d["t_ms"] <= 220): errs.append(f"click hold {u['t_ms'] - d['t_ms']:.0f}ms outside 100-220")
        if moves or vs: errs.append("unexpected moves/scroll")
    elif sc == "right_drag_tap":
        # no physical click, tap-to-click OFF => macOS scrolls instead of right-dragging
        if R or L: errs.append(f"no click + tap off: must not press buttons, got {names[:12]}")
        if not vs: errs.append("expected vscroll (two-finger drag without click = scroll)")
        if moves: errs.append("pointer not frozen during scroll")
    elif sc == "right_drag_click":
        if len(R) != 1: errs.append(f"expected 1 right drag, got {len(R)}: {names[:12]}")
        else:
            d, u = R[0]
            mv = [m for m in moves if d["t_ms"] <= m["t_ms"] <= u["t_ms"]]
            if len(mv) < 20: errs.append(f"expected >=20 moves inside right drag, got {len(mv)}")
            if d["why"] != "click-bit": errs.append(f"rdown reason {d['why']}")
        if vs or L: errs.append("unexpected scroll/left")
    elif sc == "left_drag_tap":
        if L or R: errs.append(f"no click + tap off: no button ops allowed, got {names[:12]}")
        if len(moves) < 20: errs.append(f"expected pointer moves, got {len(moves)}")
        if vs: errs.append("unexpected scroll")
    elif sc == "scroll2_slow":
        if not vs: errs.append("no vscroll")
        if L or R: errs.append(f"unexpected buttons {names[:12]}")
        if moves: errs.append(f"pointer not frozen during scroll: {len(moves)} moves")
        if hs: errs.append("unexpected hscroll")
        pos = sum(v["d"] for v in vs if v["t_ms"] < 650)
        neg = sum(v["d"] for v in vs if 650 <= v["t_ms"] < 1350)
        if not (pos < 0 and neg > 0): errs.append(f"sign: finger up must give NEGATIVE wheel units (first half {pos}, second {neg})")
        if any(v["why"] == "momentum" for v in vs): errs.append("unexpected momentum (slow scroll)")
    elif sc == "scroll2_flick":
        mom = [v for v in vs if v["why"] == "momentum"]
        if not mom: errs.append("no momentum ops after flick")
        if L or R: errs.append("unexpected buttons")
        if moves: errs.append("pointer not frozen")
        if mom and sum(v["d"] for v in mom) >= 0: errs.append("momentum direction: finger up flick must give NEGATIVE wheel units")
        scr = [v for v in vs if v["why"] == "scroll"]
        if not scr or sum(v["d"] for v in scr) >= 0: errs.append("flick scroll direction wrong")
    elif sc == "scroll2_horiz":
        if not hs: errs.append("no hscroll")
        if L or R: errs.append("unexpected buttons")
        if moves: errs.append("pointer not frozen")
        if len(vs) > 2: errs.append("unexpected vertical scroll")
        neg = sum(h["d"] for h in hs if h["t_ms"] < 650)
        pos = sum(h["d"] for h in hs if 650 <= h["t_ms"] < 1350)
        if not (neg < 0 and pos > 0): errs.append(f"sign: finger right must give NEGATIVE hwheel (first half {neg}, second {pos})")
    elif sc == "edge_codes":
        if kinds(ops, BTN + ("vscroll", "hscroll")): errs.append(f"unexpected ops {names[:12]}")
    else:
        errs.append("no expectations defined")
    return errs


def check_tap_on(sc, ops):
    """tap_to_click=True: the optional tap-enabled variant."""
    errs = []
    names = [o["op"] for o in ops]
    moves = [o for o in ops if o["op"] == "move"]
    vs = [o for o in ops if o["op"] == "vscroll"]
    L = pairs(ops, "ldown", "lup")
    R = pairs(ops, "rdown", "rup")
    if sc == "tap1":
        if len(L) != 3: errs.append(f"tap on: expected 3 left clicks at lift, got {len(L)}")
        if moves or vs or R: errs.append("unexpected moves/scroll/right")
    elif sc == "tap2":
        if len(R) != 3: errs.append(f"tap on: expected 3 right clicks at lift, got {len(R)}")
        if moves or vs or L: errs.append("unexpected moves/scroll/left")
    elif sc == "left_drag_tap":
        if len(L) != 1: errs.append(f"tap on: expected 1 left drag, got {len(L)}")
        else:
            d, u = L[0]
            mv = [m for m in moves if d["t_ms"] <= m["t_ms"] <= u["t_ms"]]
            if len(mv) < 20: errs.append(f"expected >=20 moves inside drag, got {len(mv)}")
            if d["why"] != "tapdrag": errs.append(f"ldown reason {d['why']}")
        if R or vs: errs.append("unexpected right/scroll")
    elif sc == "right_drag_tap":
        if len(R) != 1: errs.append(f"tap on: expected 1 right drag, got {len(R)} pairs {names[:12]}")
        else:
            d, u = R[0]
            mv = [m for m in moves if d["t_ms"] <= m["t_ms"] <= u["t_ms"]]
            if len(mv) < 15: errs.append(f"expected >=15 moves inside right drag, got {len(mv)}")
            if d["why"] != "rightdrag-hold": errs.append(f"rdown reason {d['why']}")
        if vs or L: errs.append("unexpected scroll/left")
    return errs


def mk(t_ms, pts, click=0):
    """frame dict: pts = [(id, x_mm, y_mm)]"""
    return {"t_ns": int(t_ms * 1e6), "click": click, "clicks": click, "n": len(pts),
            "touches": [{"id": i, "st": 0x80, "x_mm": x, "y_mm": y} for i, x, y in pts]}


def extra_tests(cfg, label):
    """hand-built cases: staggered lifts, jitter, second finger joining, hold-release."""
    out = []
    dt = 11.1
    tap = cfg.get("tap_to_click", recognizer.DEFAULTS["tap_to_click"])

    # 1. two-finger tap with staggered lift + jitter (40 ms hold)
    fr = []
    for i in range(4):
        fr.append(mk(i * dt, [(1, 80 - 3.0 + (0.2 if i % 2 else -0.2), 57 + (0.1 if i % 2 else 0)), (2, 80 + 3.0, 57)]))
    fr += [mk(4 * dt, [(1, 80 - 3.0, 57)]), mk(5 * dt, [(1, 80 - 2.9, 57.1)]), mk(6 * dt, [])]
    names = [o["op"] for o in recognizer.run_frames(fr, cfg)]
    exp = ["rdown", "rup"] if tap else []
    out.append((label + "two-finger tap, staggered lift + jitter", names == exp, names))

    # 2. single-finger tap (two short frames)
    fr = [mk(0, [(1, 80, 57)]), mk(dt, [(1, 80, 57)]), mk(2 * dt, [])]
    names = [o["op"] for o in recognizer.run_frames(fr, cfg)]
    exp = ["ldown", "lup"] if tap else []
    out.append((label + "single-finger tap", names == exp, names))

    # 2b. staggered two-finger physical click: press with one just-landed finger, second finger
    #     lands within right_click_delay_ms (200 ms of the first finger's landing) => RIGHT click
    fr = [mk(0, [(1, 80, 57)]), mk(11, [(1, 80, 57)], click=1), mk(22, [(1, 80, 57)], click=1),
          mk(33, [(1, 80, 57), (2, 100, 40)], click=1), mk(44, [(1, 80, 57), (2, 100, 40)], click=1),
          mk(55, [(1, 80, 57), (2, 100, 40)], click=1), mk(66, [])]
    ops = recognizer.run_frames(fr, cfg)
    names = [o["op"] for o in ops]
    right_in_time = (names == ["rdown", "rup"] and abs(ops[0]["t_ms"] - 33.0) < 0.01)
    out.append((label + "staggered 2-finger click, 2nd finger 33 ms after press => right", right_in_time, [(o["op"], o["t_ms"]) for o in ops]))

    # 2c. same, but the second finger lands AFTER the delay (t_land + 200 ms) => plain LEFT click
    fr = [mk(0, [(1, 80, 57)]), mk(11, [(1, 80, 57)], click=1), mk(150, [(1, 80, 57)], click=1),
          mk(210, [(1, 80, 57)], click=1), mk(300, [(1, 80, 57), (2, 100, 40)], click=1),
          mk(320, [(1, 80, 57), (2, 100, 40)], click=0), mk(350, [(1, 80, 57)], click=0)]
    ops = recognizer.run_frames(fr, cfg)
    names = [o["op"] for o in ops]
    out.append((label + "staggered 2-finger click, 2nd finger too late (300 ms) => left", names == ["ldown", "lup"], [(o["op"], o["t_ms"]) for o in ops]))

    # 2d. ordinary single-finger click with the finger resting long before the press:
    #     immediate ldown (no deferral; the 200 ms window is measured from the finger's landing)
    fr = [mk(0, [(1, 80, 57)]), mk(250, [(1, 80, 57)], click=1), mk(280, [(1, 80, 57)], click=1),
          mk(300, [(1, 80, 57)], click=0), mk(320, [])]
    ops = recognizer.run_frames(fr, cfg)
    names = [o["op"] for o in ops]
    ok = names == ["ldown", "lup"] and abs(ops[0]["t_ms"] - 250.0) < 0.01
    out.append((label + "resting finger click => immediate ldown (no deferral)", ok, [(o["op"], o["t_ms"]) for o in ops]))

    # 3. two fingers held 300 ms with tiny jitter then released
    fr = [mk(i * dt, [(1, 77 + 0.1 * (i % 2), 57), (2, 83, 57)]) for i in range(27)] + [mk(27 * dt, [])]
    names = [o["op"] for o in recognizer.run_frames(fr, cfg)]
    exp = ["rdown", "rup"] if tap else []
    out.append((label + "two-finger hold-release 300 ms", names == exp, names))

    # 4. two fingers held 400 ms still then moved up 12 mm: scroll (never right-drag without click)
    fr = [mk(i * dt, [(1, 77, 50), (2, 83, 50)]) for i in range(36)]
    t = 36 * dt
    for i in range(40):
        fr.append(mk(t, [(1, 77, 50 + i * 0.3), (2, 83, 50 + i * 0.3)])); t += dt
    fr.append(mk(t, []))
    ops = recognizer.run_frames(fr, cfg)
    names = [o["op"] for o in ops]
    if tap:
        # tap mode: a still two-finger hold arms the tap-hold right-drag; moving starts it
        ok4 = ("rdown" in names and "rup" in names and "vscroll" not in names)
        msg = "two fingers held 400 ms then move => tap-hold RIGHT DRAG"
    else:
        ok4 = ("vscroll" in names) and not any(n in names for n in ("ldown", "rdown", "lup", "rup"))
        msg = "two fingers held 400 ms then move => scroll, no button"
    out.append((label + msg, ok4, sorted(set(names))))

    # 5. one finger held 600 ms then released: nothing without tap; left click with tap
    fr = [mk(i * dt, [(1, 80, 57)]) for i in range(54)] + [mk(54 * dt, [])]
    names = [o["op"] for o in recognizer.run_frames(fr, cfg)]
    exp = ["ldown", "lup"] if tap else []
    out.append((label + "one finger hold 600 ms + release", names == exp, names))

    # 6. second finger joins a moving single finger, both move up: scroll, no button
    fr = []
    t = 0.0
    for i in range(10):
        fr.append(mk(t, [(1, 80, 57 + i * 0.4)])); t += dt
    for i in range(40):
        fr.append(mk(t, [(1, 80, 60.6 + i * 0.3), (2, 86, 60.6 + i * 0.3)])); t += dt
    fr.append(mk(t, []))
    names = [o["op"] for o in recognizer.run_frames(fr, cfg)]
    out.append((label + "second finger joins a moving finger => scroll only",
                ("vscroll" in names) and not any(n in names for n in ("ldown", "rdown", "lup", "rup")), sorted(set(names))))

    # 6b. sign conventions: finger up/right => dx>0, dy<0 in Windows screen convention
    fr = [mk(i * dt, [(1, 80 + i * 0.5, 57 + i * 0.5)]) for i in range(24)] + [mk(24 * dt, [])]
    ops = recognizer.run_frames(fr, cfg)
    sx = sum(o["dx"] for o in ops if o["op"] == "move"); sy = sum(o["dy"] for o in ops if o["op"] == "move")
    out.append((label + "sign: finger up+right => dx>0, dy<0", sx > 0 and sy < 0, (sx, sy)))

    # 6c. POINTER FINGER = the TOPMOST finger down (2026-12-18 ambiguous session): the finger
    #     with the largest MT y (closest to the top edge of the pad) drives the cursor. A finger
    #     landing below it and moving alone is ignored; a finger landing above it takes the
    #     pointer anchored at its landing point (no jump). Two fingers moving CONCURRENTLY are
    #     a scroll (tested separately).
    if not tap:
        fr = []
        for i in range(20):                          # f1 (topmost) moves up 5.7 mm
            fr.append(mk(i * dt, [(1, 80.0, 50.0 + i * 0.3)]))
        for i in range(20, 45):                      # f2 lands BELOW f1 (stays still)
            fr.append(mk(i * dt, [(1, 80.0, 55.7), (2, 86.0, 40.0)]))
        for i in range(45, 65):                      # f2 moves up 5.4 mm alone; f1 still
            fr.append(mk(i * dt, [(1, 80.0, 55.7), (2, 86.0, 40.0 + (i - 44) * 0.3)]))
        for i in range(65, 75):                      # both still ~110 ms (finger handover pause)
            fr.append(mk(i * dt, [(1, 80.0, 55.7), (2, 86.0, 45.8)]))
        for i in range(75, 95):                      # f1 (topmost) moves up alone; f2 still
            fr.append(mk(i * dt, [(1, 80.0, 55.7 + (i - 74) * 0.3), (2, 86.0, 45.8)]))
        fr.append(mk(95 * dt, []))
        ops = recognizer.run_frames(fr, cfg)
        mv = [o for o in ops if o["op"] == "move"]
        frozen = [o for o in mv if 46 * dt <= o["t_ms"] <= 74 * dt]
        later = [o for o in mv if o["t_ms"] > 75 * dt]
        mdy = max([abs(o.get("dy", 0)) for o in mv] or [0])
        out.append((label + "topmost finger drives: lower finger moving alone is ignored",
                    sorted(set(o["op"] for o in ops)) == ["move"] and len(frozen) == 0 and len(later) >= 8
                    and mdy <= 5, (sorted(set(o["op"] for o in ops)), len(frozen), len(later), mdy)))

    fr = []
    for i in range(20):
        fr.append(mk(i * dt, [(1, 80.0, 50.0 + i * 0.3)]))
    for i in range(20, 45):                      # f2 lands ABOVE f1 (y=60 > 55.7) and stays still
        fr.append(mk(i * dt, [(1, 80.0, 55.7), (2, 86.0, 60.0)]))
    for i in range(45, 65):                      # f2 (topmost) moves up alone; f1 stays
        fr.append(mk(i * dt, [(1, 80.0, 55.7), (2, 86.0, 60.0 + (i - 44) * 0.3)]))
    fr.append(mk(65 * dt, []))
    ops = recognizer.run_frames(fr, cfg)
    mv = [o for o in ops if o["op"] == "move"]
    frozen = [o for o in mv if 20 * dt + 0.1 <= o["t_ms"] <= 45 * dt - 1]
    later = [o for o in mv if o["t_ms"] > 45 * dt]
    mdy = max([abs(o.get("dy", 0)) for o in mv] or [0])
    out.append((label + "finger landing above takes the pointer (anchored, no jump)",
                sorted(set(o["op"] for o in ops)) == ["move"] and len(frozen) == 0 and len(later) >= 8
                and sum(o["dy"] for o in later) < -8 and mdy <= 5,
                (sorted(set(o["op"] for o in ops)), len(frozen), len(later), mdy)))

    if not tap:
        # 6d. the topmost finger lifts: the next topmost takes over, anchored (no jump).
        #     Only one finger moves at a time so no scroll starts.
        fr = []
        for i in range(20):                          # f1 (topmost) moves up alone
            fr.append(mk(i * dt, [(1, 80.0, 54.0 + i * 0.3), (2, 86.0, 50.0)]))
        for i in range(20, 45):                      # f1 lifts; f2 still
            fr.append(mk(i * dt, [(2, 86.0, 50.0)]))
        for i in range(45, 65):                      # f2 moves up alone
            fr.append(mk(i * dt, [(2, 86.0, 50.0 + (i - 44) * 0.3)]))
        fr.append(mk(65 * dt, []))
        ops = recognizer.run_frames(fr, cfg)
        mv = [o for o in ops if o["op"] == "move"]
        mdy = max([abs(o.get("dy", 0)) for o in mv] or [0])
        out.append((label + "topmost lifts => next topmost takes over, anchored",
                    sorted(set(o["op"] for o in ops)) == ["move"] and len([m for m in mv if m["t_ms"] < 20 * dt]) >= 8
                    and len([m for m in mv if m["t_ms"] > 45 * dt]) >= 8 and mdy <= 5,
                    (len(mv), mdy)))

    # 6e. 2-finger click + 3rd finger + one original lifts: no jump; drag continues with the
    #     topmost remaining finger (movement stops before the click is released)
    fr = []
    for i in range(40):
        y = 50.0 + (i - 4) * 0.3 if i <= 28 else 50.0 + (28 - 4) * 0.3
        if i < 15:
            pts = [(1, 76.0, y + 7.0), (2, 84.0, y), (3, 80.0, y - 8.0)] if i >= 10 else [(1, 76.0, y + 7.0), (2, 84.0, y)]
        else:
            pts = [(2, 84.0, y), (3, 80.0, y - 8.0)]          # finger 1 (topmost) lifts at i=15
        fr.append(mk(i * dt, pts, click=1 if 2 <= i < 35 else 0))
    fr.append(mk(40 * dt, []))
    ops = recognizer.run_frames(fr, cfg)
    names = [o["op"] for o in ops]
    mdy = max(abs(o.get("dy", 0)) for o in ops if o["op"] == "move")
    out.append((label + "2-finger click + 3rd finger + lift original: no jump, drag continues",
                names.count("rdown") == 1 and names.count("rup") == 1 and names.count("move") >= 20
                and "vscroll" not in names and mdy <= 6, (sorted(set(names)), mdy)))

    if not tap:
        # 6f. scroll gate: two fingers landing seconds apart, then BOTH move -> scroll
        #     (no join window: a03/a12/a13 of the ambiguous session)
        fr = [mk(i * dt, [(1, 78.0, 50.0)]) for i in range(40)]
        for i in range(40, 220):                 # finger 2 lands 444 ms later
            y = 50.0 if i < 100 else 50.0 + (i - 99) * 0.3
            fr.append(mk(i * dt, [(1, 78.0, y), (2, 84.0, y)]))
        fr.append(mk(220 * dt, []))
        ops = recognizer.run_frames(fr, cfg)
        names = sorted(set(o["op"] for o in ops))
        out.append((label + "scroll engages when 2 fingers (landed 0.44 s apart) both move",
                    names == ["vscroll"], names))

        # 6g. scroll -> lift one finger mid-scroll -> pointer resumes anchored, no jump
        fr = []
        for i in range(100):
            y = 50.0 + i * 0.3
            pts = [(1, 78.0, y), (2, 84.0, y)] if i < 40 else [(2, 84.0, y)]
            fr.append(mk(i * dt, pts))
        fr.append(mk(100 * dt, []))
        ops = recognizer.run_frames(fr, cfg)
        names = [o["op"] for o in ops]
        mv = [o for o in ops if o["op"] == "move"]
        mdy = max([abs(o.get("dy", 0)) for o in mv] or [0])
        out.append((label + "scroll: lift one finger -> pointer resumes anchored",
                    "vscroll" in names and len(mv) >= 20 and len([m for m in mv if m["t_ms"] < 40 * dt]) == 0
                    and mdy <= 5, (sorted(set(names)), len(mv), mdy)))

        # 6h. during a held click (drag) two moving fingers never scroll
        fr = []
        for i in range(40):
            y = 50.0 + (i - 4) * 0.3 if i <= 28 else 50.0 + (28 - 4) * 0.3
            fr.append(mk(i * dt, [(1, 78.0, y), (2, 84.0, y)], click=1 if 2 <= i < 35 else 0))
        fr.append(mk(40 * dt, []))
        ops = recognizer.run_frames(fr, cfg)
        names = [o["op"] for o in ops]
        mdy = max(abs(o.get("dy", 0)) for o in ops if o["op"] == "move")
        out.append((label + "drag with 2 fingers moving: no scroll, no jump",
                    names.count("rdown") == 1 and names.count("rup") == 1 and "vscroll" not in names
                    and names.count("move") >= 20 and mdy <= 5, (sorted(set(names)), mdy)))

    # 7. physical click with one finger / two fingers
    fr = [mk(i * dt, [(1, 80, 57)], click=1 if 2 <= i < 12 else 0) for i in range(16)] + [mk(16 * dt, [])]
    names = [o["op"] for o in recognizer.run_frames(fr, cfg)]
    out.append((label + "1-finger physical click => ldown/lup",
                names == ["ldown", "lup"], names))
    fr = [mk(i * dt, [(1, 77, 57), (2, 83, 57)], click=1 if 2 <= i < 12 else 0) for i in range(16)] + [mk(16 * dt, [])]
    names = [o["op"] for o in recognizer.run_frames(fr, cfg)]
    out.append((label + "2-finger physical click => rdown/rup",
                names == ["rdown", "rup"], names))
    return out


def main():
    verbose = "-v" in sys.argv
    scenarios = sorted(f[len("reports-"):-len(".jsonl")] for f in os.listdir(SYNTH) if f.startswith("reports-"))
    bad = 0
    lines = []
    for sc in scenarios:
        frames = load_frames(sc)
        ops = recognizer.run_frames(frames)
        errs = check(sc, ops)
        ok = not errs
        bad += 0 if ok else 1
        counts = {}
        for o in ops:
            counts[o["op"]] = counts.get(o["op"], 0) + 1
        line = f"{sc:18s} ops={str(counts)[:80]:80s} {'OK' if ok else 'FAIL'}"
        print(line); lines.append(line)
        for e in errs:
            print("    ", e)
        if verbose:
            for o in ops[:12]:
                print("      ", o)
    # tap-enabled pass
    for sc in TAP_SCENARIOS:
        ops = recognizer.run_frames(load_frames(sc), {"tap_to_click": True})
        errs = check_tap_on(sc, ops)
        ok = not errs
        bad += 0 if ok else 1
        counts = {}
        for o in ops:
            counts[o["op"]] = counts.get(o["op"], 0) + 1
        line = f"tap_on:{sc:11s} ops={str(counts)[:80]:80s} {'OK' if ok else 'FAIL'}"
        print(line); lines.append(line)
        for e in errs:
            print("    ", e)
    # extras
    for cfg, label in (({}, ""), ({"tap_to_click": True}, "tap_on: ")):
        for name, ok, detail in extra_tests(cfg, label):
            bad += 0 if ok else 1
            print(f"extra: {name:66s} {'OK' if ok else 'FAIL'}  {'' if ok else detail}")
            lines.append(f"extra: {name:66s} {'OK' if ok else 'FAIL'}")
    n_extra = sum(1 for l in lines if l.startswith("extra:"))
    print(f"TOTAL: {len(scenarios)} scenarios + {len(TAP_SCENARIOS)} tap-on + {n_extra} extra cases, "
          f"{'ALL OK' if bad == 0 else f'{bad} FAILED'}")
    with open(os.path.join(SYNTH, "RECOGNIZER_TEST.txt"), "w") as f:
        f.write("\n".join(lines) + "\n")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
