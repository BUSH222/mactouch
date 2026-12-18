#!/usr/bin/env python3
"""fit_macos_gains.py — derive the macOS control law from a real guided capture (src=mt + src=ev).

Validated on data/sessions/guided-20261217-164451.jsonl (first guided session, Tap to click OFF,
macOS 15.8.3). Everything printed is computed from the capture; nothing is assumed.

Conventions used here:
  * finger positions: MultitouchSupport normalised x,y in [0,1] -> mm via the pad's physical
    size 160.0 x 114.9 mm (same calibration the Windows decoder uses: Linux hid-magicmouse
    TRACKPAD2_DIMENSION_X/Y over the raw logical range).
  * active fingers: MT touch state in (3=make, 4=touch, 5=break); state 7 = out-of-range (size 0).
  * scroll amounts: fixAxis1/2 are line deltas with 0.1-line resolution; ptAxis1/2 are the pixel
    deltas apps receive = ~10 x fixAxis (measured median ratio 10.06); dAxis = rounded lines.
  * signs measured here: fingers up (dy_mm > 0) -> ptAxis1 < 0  (natural scrolling);
    fingers right (dx_mm > 0) -> ptAxis2 > 0.

Outputs (markdown, stdout):
  1  pointer gain  g(v) px/mm vs finger speed, windowed (3 events, >=0.3 mm, edges excluded)
  2  scroll gain   px/mm vs finger speed, per scroll episode (phase 1..4) + power-law fit
  3  momentum      decay constant lambda, initial/last ratio, duration, profile table
  4  thresholds    pointer deadband, scroll-engage displacement, no-scroll(tap) displacements
  5  click timing  contact->button, button hold, button->lift
  6  guide steps present
"""
import bisect
import math
import os
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tp2

W_MM, H_MM = 160.0, 114.9
SCROLL_PT_PER_LINE = 10.06          # measured: ptAxis / fixAxis
SPEED_BINS = [(0, 15), (15, 30), (30, 50), (50, 80), (80, 120), (120, 180), (180, 270), (270, 400), (400, 600), (600, 1000)]


def active(r):
    return [f for f in r["fingers"] if f.get("st") in (3, 4, 5)]


def centroid(fs):
    return (sum(f["x"] for f in fs) / len(fs) * W_MM, sum(f["y"] for f in fs) / len(fs) * H_MM)


class Interp:
    """linear interpolation of the MT centroid (constant finger count only)."""

    def __init__(self, recs, a, b):
        self.s = []
        for r in recs:
            if a <= r["t"] <= b:
                fs = active(r)
                if fs:
                    c = centroid(fs)
                    self.s.append((r["t"], len(fs), c[0], c[1]))
        self.t = [x[0] for x in self.s]

    def at(self, t):
        i = bisect.bisect_left(self.t, t)
        if i <= 0 or i >= len(self.s):
            return None
        t0, n0, x0, y0 = self.s[i - 1]
        t1, n1, x1, y1 = self.s[i]
        if n0 != n1 or t1 - t0 > 60e6:
            return None
        w = (t - t0) / (t1 - t0)
        return (n0, x0 + (x1 - x0) * w, y0 + (y1 - y0) * w)


class Cap:
    def __init__(self, path):
        self.recs = tp2.load_capture(path)
        self.mt = [r for r in self.recs if r["src"] == "mt"]
        self.ev = [r for r in self.recs if r["src"] == "ev"]
        self.notes = [r for r in self.recs if r["src"] == "note"]
        self.meta = [r for r in self.recs if r["src"] == "meta"]
        t0 = next((r.get("t0") for r in self.meta if r.get("event") == "start"), None)
        self.t0 = t0 if t0 is not None else self.recs[0]["t"]
        dones = [(r["id"], r["t"]) for r in self.notes if r.get("note") == "step_done"]
        self.win = {}
        start = self.t0
        for idn, t in dones:
            self.win[idn] = (start, t)
            start = t

    def w(self, name):
        return self.win.get(name)


def median(v):
    v = sorted(v)
    return statistics.median(v) if v else float("nan")


def pct(v, f):
    v = sorted(v)
    return v[int(f * (len(v) - 1))] if v else float("nan")


# ───────────────────────── 1. pointer gain ─────────────────────────
def pointer_gain(cap, k=3, min_mm=0.3, dt_max=0.08, gap_max=0.035):
    rows = []
    for name, (a, b) in cap.win.items():
        MI = Interp(cap.mt, a, b)
        E = [e for e in cap.ev if a <= e["t"] <= b and e["type"] in ("move", "ldrag", "rdrag")]
        for i in range(k, len(E)):
            eA, eB = E[i - k], E[i]
            dt = (eB["t"] - eA["t"]) / 1e9
            if dt <= 0 or dt > dt_max:
                continue
            if any(E[j]["t"] - E[j - 1]["t"] > gap_max * 1e9 for j in range(i - k + 1, i + 1)):
                continue
            pA, pB = MI.at(eA["t"]), MI.at(eB["t"])
            if not pA or not pB or pA[0] != pB[0] or pA[0] not in (1, 2):
                continue
            mm = math.hypot(pB[1] - pA[1], pB[2] - pA[2])
            if mm < min_mm:
                continue
            # a window that touches the screen border (cursor clamped) is unusable
            if any(E[j]["x"] <= 1 or E[j]["y"] <= 1 or E[j]["x"] >= 2815 or E[j]["y"] >= 1759 for j in range(i - k, i + 1)):
                continue
            px = math.hypot(sum(E[j]["dx"] for j in range(i - k + 1, i + 1)), sum(E[j]["dy"] for j in range(i - k + 1, i + 1)))
            rows.append((mm / dt, px / mm, name, eB["type"]))
    return rows


def pointer_sign(cap, name="move1"):
    """correlation between finger displacement (MT, up-positive) and cursor displacement (CG, down-positive)"""
    a, b = cap.w(name)
    MI = Interp(cap.mt, a, b)
    E = [e for e in cap.ev if a <= e["t"] <= b and e["type"] == "move"]
    xs, ys = [], []
    for i in range(1, len(E)):
        e0, e1 = E[i - 1], E[i]
        if e1["t"] - e0["t"] > 40e6:
            continue
        p0, p1 = MI.at(e0["t"]), MI.at(e1["t"])
        if not p0 or not p1 or p0[0] != 1 or p1[0] != 1:
            continue
        dx_mm, dy_mm = p1[1] - p0[1], p1[2] - p0[2]
        dpx, dpy = e1["x"] - e0["x"], e1["y"] - e0["y"]
        if abs(dx_mm) > 0.05 and abs(dpx) > 0.5:
            xs.append((dx_mm, dpx))
        if abs(dy_mm) > 0.05 and abs(dpy) > 0.5:
            ys.append((dy_mm, dpy))

    def corr(p):
        n = len(p)
        mx = sum(q[0] for q in p) / n
        my = sum(q[1] for q in p) / n
        num = sum((q[0] - mx) * (q[1] - my) for q in p)
        den = math.sqrt(sum((q[0] - mx) ** 2 for q in p) * sum((q[1] - my) ** 2 for q in p))
        return num / den if den else float("nan")

    return len(xs), corr(xs), len(ys), corr(ys)


def table(rows, value_idx=1, bins=SPEED_BINS, min_n=4):
    out = []
    for lo, hi in bins:
        v = [r[value_idx] for r in rows if lo <= r[0] < hi]
        if len(v) < min_n:
            continue
        out.append((lo, hi, len(v), median(v), pct(v, 0.25), pct(v, 0.75)))
    return out


def power_fit(pts):
    """least squares on ln g = ln a + p ln v for the (v, g) points"""
    xs = [math.log(p[0]) for p in pts]
    ys = [math.log(p[1]) for p in pts]
    n = len(xs)
    mx, my = sum(xs) / n, sum(ys) / n
    p = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)
    a = math.exp(my - p * mx)
    resid = [y - (math.log(a) + p * x) for x, y in zip(xs, ys)]
    return a, p, max(abs(r) for r in resid)


# ───────────────────────── 2. scroll gain ─────────────────────────
def scroll_episodes(cap, name):
    """phase-1..phase-4 scroll episodes in a step window; returns list of dicts."""
    w = cap.w(name)
    if not w:
        return []
    a, b = w
    E = [e for e in cap.ev if a <= e["t"] <= b and e["type"] == "scroll" and e.get("cont") == 1]
    eps, cur = [], None
    for e in E:
        if e["phase"] == 1:
            cur = {"t0": e["t"], "ev": []}
        if cur is not None and e["phase"] in (1, 2):
            cur["ev"].append(e)
        if cur is not None and e["phase"] in (4, 8):
            cur["t1"] = e["t"]
            cur["cancelled"] = e["phase"] == 8
            eps.append(cur)
            cur = None
    out = []
    for ep in eps:
        if "t1" not in ep:
            continue
        t0, t1 = ep["t0"], ep["t1"]
        F = []
        for r in cap.mt:
            if t0 - 30e6 <= r["t"] <= t1 + 10e6:
                fs = active(r)
                if len(fs) == 2:
                    c = centroid(fs)
                    F.append((r["t"], c[0], c[1]))
        if len(F) < 2:
            continue
        dx = sum(F[i][1] - F[i - 1][1] for i in range(1, len(F)))
        dy = sum(F[i][2] - F[i - 1][2] for i in range(1, len(F)))
        l1 = sum(e["fixAxis1"] for e in ep["ev"])
        l2 = sum(e["fixAxis2"] for e in ep["ev"])
        dur = (t1 - t0) / 1e9
        kind = "V" if abs(l1) >= abs(l2) else "H"
        amt_px = SCROLL_PT_PER_LINE * (l1 if kind == "V" else l2)
        mm = dy if kind == "V" else dx
        if abs(mm) < 2.0:
            continue
        out.append({"step": name, "kind": kind, "cancelled": ep.get("cancelled", False), "dur": dur,
                    "lines": (l1, l2), "mm": mm, "px": amt_px, "speed": abs(mm) / dur if dur > 0 else 0,
                    "gain": amt_px / mm, "t0": t0, "ev": ep["ev"]})
    return out


# ───────────────────────── 3. momentum ─────────────────────────
def momentum(cap, lam_cut=8.0):
    E = [e for e in cap.ev if e["type"] == "scroll" and e.get("cont") == 1 and e.get("mom") in (1, 2, 3)]
    segs, cur = [], None
    for e in E:
        if e["mom"] == 1:
            if cur:
                segs.append(cur)
            cur = [e]
        elif cur is not None:
            cur.append(e)
            if e["mom"] == 3:
                segs.append(cur)
                cur = None
    if cur:
        segs.append(cur)
    res = []
    for seg in segs:
        t0 = seg[0]["t"]
        pts = [((e["t"] - t0) / 1e9, abs(e["ptAxis1"]), e["ptAxis1"]) for e in seg]
        if len(seg) < 10 or abs(seg[0]["ptAxis1"]) < 20:
            continue          # tiny/zero-delta momentum stubs (no real momentum)
        sel = [(t, a) for t, a, _ in pts if a >= lam_cut]
        lam = float("nan")
        if len(sel) >= 4:
            xs = [s[0] for s in sel]
            ys = [math.log(s[1]) for s in sel]
            n = len(xs)
            mx, my = sum(xs) / n, sum(ys) / n
            lam = -sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)
        pre = [e for e in cap.ev if e["type"] == "scroll" and e.get("cont") == 1 and e.get("phase") == 2 and t0 - 100e6 <= e["t"] < t0]
        ph4 = [e for e in cap.ev if e["type"] == "scroll" and e.get("phase") == 4 and e["t"] < t0]
        res.append({"t0": t0, "n": len(seg), "dur": (seg[-1]["t"] - t0) / 1e9, "lam": lam,
                    "pt_first": seg[0]["ptAxis1"], "pre": pre[-1]["ptAxis1"] if pre else None,
                    "total": sum(e["ptAxis1"] for e in seg),
                    "gap4": (t0 - ph4[-1]["t"]) / 1e6 if ph4 else float("nan"),
                    "profile": pts})
    return res


def momentum_profile(segs, step=0.1, tmax=1.2):
    """median normalised amplitude |pt(t)| / |pt_first| at t = 0, 0.1, ... seconds"""
    out = []
    t = 0.0
    while t <= tmax + 1e-9:
        vals = []
        for s in segs:
            pts = s["profile"]
            p0 = abs(s["pt_first"])
            best = min(pts, key=lambda p: abs(p[0] - t))
            if abs(best[0] - t) <= 0.02 and best[1] > 0:
                vals.append(best[1] / p0)
        out.append((t, len(vals), median(vals)))
        t += step
    return out


# ───────────────────────── 4. thresholds ─────────────────────────
def contacts(cap, name, nreq):
    a, b = cap.w(name)
    M = [r for r in cap.mt if a <= r["t"] <= b]
    eps, cur = [], None
    for r in M:
        n = len(active(r))
        if n >= nreq and cur is None:
            cur = {"t0": r["t"], "frames": [r]}
        elif cur is not None:
            if n == 0:
                cur["t1"] = r["t"]
                eps.append(cur)
                cur = None
            else:
                cur["frames"].append(r)
    if cur:
        eps.append(cur)
    return eps


def thresholds(cap):
    pointer_rows, scroll_rows, tap_rows = [], [], []
    for name in ("move1", "move1_fast", "drag1_tap", "scroll1", "click1_drag", "drag2_right", "click2_drag_right"):
        w = cap.w(name)
        if not w:
            continue
        a, b = w
        evs = [e for e in cap.ev if a <= e["t"] <= b and e["type"] in ("move", "ldrag", "rdrag")]
        for ep in contacts(cap, name, 1):
            fs = [f for f in ep["frames"] if len(active(f)) == 1]
            if len(fs) < 5:
                continue
            mv = [e for e in evs if ep["t0"] <= e["t"] <= ep.get("t1", fs[-1]["t"])]
            if not mv:
                continue
            c0 = centroid(active(fs[0]))
            first = mv[0]
            f = fs[0]
            for ff in fs:
                if ff["t"] <= first["t"]:
                    f = ff
            c1 = centroid(active(f))
            pointer_rows.append((name, (first["t"] - ep["t0"]) / 1e6, math.hypot(c1[0] - c0[0], c1[1] - c0[1])))
    for name in ("scroll2_slow", "scroll2_horiz", "scroll2_flick", "tap2", "click2", "drag2_right", "click2_drag_right"):
        w = cap.w(name)
        if not w:
            continue
        a, b = w
        evs = [e for e in cap.ev if a <= e["t"] <= b and e["type"] == "scroll" and e.get("cont") == 1]
        for ep in contacts(cap, name, 2):
            f2 = [f for f in ep["frames"] if len(active(f)) >= 2]
            if len(f2) < 3:
                continue
            c0 = centroid(active(f2[0]))
            t_end = ep.get("t1", f2[-1]["t"])
            ph1 = [e for e in evs if ep["t0"] <= e["t"] <= t_end and e["phase"] == 1]
            if ph1:
                e = ph1[0]
                fr = [f for f in f2 if f["t"] <= e["t"]]
                c1 = centroid(active(fr[-1])) if fr else c0
                scroll_rows.append((name, (e["t"] - ep["t0"]) / 1e6, math.hypot(c1[0] - c0[0], c1[1] - c0[1])))
            else:
                ds = [math.hypot(centroid(active(f))[0] - c0[0], centroid(active(f))[1] - c0[1]) for f in f2]
                tap_rows.append((name, (t_end - ep["t0"]) / 1e6, max(ds)))
    return pointer_rows, scroll_rows, tap_rows


# ───────────────────────── 5. click timing ─────────────────────────
def click_timing(cap):
    rows = []
    for nm in ("click1", "click1_drag", "click2", "drag2_right", "click2_drag_right"):
        w = cap.w(nm)
        if not w:
            continue
        a, b = w
        M = [r for r in cap.mt if a <= r["t"] <= b]
        E = [e for e in cap.ev if a <= e["t"] <= b and e["type"] in ("ldown", "lup", "rdown", "rup")]
        trans, prev = [], 0
        for r in M:
            n = len(active(r))
            if n != prev:
                trans.append((r["t"], n))
                prev = n
        for e in E:
            prior = [t for t, n in trans if t <= e["t"]]
            nxt = [t for t, n in trans if t > e["t"]]
            cnt = 0
            for i in range(len(M)):
                if M[i]["t"] <= e["t"]:
                    cnt = len(active(M[i]))
            since = (e["t"] - prior[-1]) / 1e6 if prior else float("nan")
            until = (nxt[0] - e["t"]) / 1e6 if nxt else float("nan")
            rows.append({"step": nm, "ev": e["type"], "fingers": cnt, "since_change": since, "until_change": until})
        i = 0
        while i + 1 < len(E):
            if E[i]["type"] in ("ldown", "rdown") and E[i + 1]["type"] in ("lup", "rup"):
                rows.append({"step": nm, "ev": "hold " + E[i]["type"] + "->" + E[i + 1]["type"], "fingers": 0,
                             "since_change": float("nan"), "until_change": (E[i + 1]["t"] - E[i]["t"]) / 1e6})
                i += 2
            else:
                i += 1
    return rows


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return
    path = sys.argv[1]
    cap = Cap(path)
    print(f"# fit: {path}\n")
    print(f"mt frames: {len(cap.mt)}   ev events: {len(cap.ev)}   steps with a window: {len(cap.win)}")
    print("step windows (ms):", {k: round((v[1] - v[0]) / 1e6) for k, v in cap.win.items()})

    # 1
    rows = pointer_gain(cap)
    tab = table(rows)
    print("\n## 1. pointer gain g(v) — cursor px per finger mm (windowed: 3 motion events, >=0.3 mm, screen edges excluded)")
    print("| finger speed mm/s | n | median px/mm | p25 | p75 |")
    print("|---|---|---|---|---|")
    for lo, hi, n, m, q1, q3 in tab:
        print(f"| {lo}-{hi} | {n} | {m:.2f} | {q1:.2f} | {q3:.2f} |")
    pts = [((lo + hi) / 2.0, m) for lo, hi, n, m, q1, q3 in tab]
    a, p, res = power_fit(pts)
    print(f"\npower-law fit on the bin medians: g(v) = {a:.3f} * v^{p:.3f}  (max |ln residual| {res:.2f})")
    per = [(nm, median([r[1] for r in rows if r[2] == nm and 20 <= r[0] < 200])) for nm in sorted(set(r[2] for r in rows))]
    print("per-step median gain at 20-200 mm/s:", ", ".join(f"{nm}={v:.2f}" for nm, v in per))
    nx, cx, ny, cy = pointer_sign(cap)
    print(f"\nsign check on move1 (finger delta vs cursor delta): corr_x = {cx:+.3f} (n={nx}), corr_y = {cy:+.3f} (n={ny})")
    print("=> screen convention: dx = +g*dx_mm (finger right -> cursor right); dy = -g*dy_mm (finger up -> negative screen dy, because MT y is up-positive and CG screen y is down-positive)")

    # 2
    eps = []
    for nm in ("scroll2_slow", "scroll2_horiz", "scroll2_flick", "drag2_right", "click2"):
        if cap.w(nm):
            eps += [e for e in scroll_episodes(cap, nm) if not e["cancelled"]]
    print("\n## 2. scroll gain — px per finger mm (px = %.2f x fixAxis lines), per scroll episode (phase 1 -> 4)" % SCROLL_PT_PER_LINE)
    print("| step | axis | dur ms | finger Δ mm | mean speed mm/s | lines | px | px/mm |")
    print("|---|---|---|---|---|---|---|---|")
    for e in eps:
        print(f"| {e['step']} | {e['kind']} | {e['dur'] * 1000:.0f} | {e['mm']:.1f} | {e['speed']:.0f} | {e['lines'][0] + e['lines'][1]:.1f} | {e['px']:.0f} | {e['gain']:.2f} |")
    good = [e for e in eps if abs(e["mm"]) >= 5.0]
    a2, p2, res2 = power_fit([(e["speed"], abs(e["gain"])) for e in good])
    print(f"\npower-law fit on the episodes (|Δmm|>=5): |g_scroll(v)| = {a2:.3f} * v^{p2:.3f} px/mm  (max |ln residual| {res2:.2f})")
    print("signs: vertical  ptAxis1 = -g * dy_mm  (finger up -> negative) ; horizontal  ptAxis2 = +g * dx_mm  (finger right -> positive)")

    # 3
    sags = momentum(cap)
    print("\n## 3. momentum (phase mom=1..3)")
    print("| # | dur ms | lambda 1/s (|pt|>=8) | pt_first px | last phase-2 px | ratio | total px | gap phase4->mom ms |")
    print("|---|---|---|---|---|---|---|---|")
    for i, s in enumerate(sags):
        ratio = (s["pt_first"] / s["pre"]) if s["pre"] else float("nan")
        print(f"| {i} | {s['dur'] * 1000:.0f} | {s['lam']:.2f} | {s['pt_first']:.0f} | {s['pre']} | {ratio:.2f} | {s['total']:.0f} | {s['gap4']:.1f} |")
    lams = [s["lam"] for s in sags if s["lam"] == s["lam"]]
    print(f"median lambda = {median(lams):.2f} 1/s  (|pt|>=2 gives ~4.5, |pt|>=20 gives ~3.85 -> slightly stretched decay; use lambda={median(lams):.2f} with the profile below)")
    print("\nnormalised decay profile |pt(t)| / |pt_first| (median over segments):")
    print("| t s | n | ratio |")
    print("|---|---|---|")
    for t, n, r in momentum_profile(sags):
        if n:
            print(f"| {t:.1f} | {n} | {r:.2f} |")

    # 4
    pr, sr, tr = thresholds(cap)
    print("\n## 4. thresholds")
    print("pointer deadband — displacement of the finger when the first move event arrives (single finger):")
    for nm, t, d in pr:
        print(f"  {nm:18s} +{t:6.0f} ms after contact, |d| = {d:.2f} mm")
    prompt = [d for _, t, d in pr if t < 1500]
    print(f"  median |d| = {median([d for _, _, d in pr]):.2f} mm ; prompt responses (<1.5 s after contact) median = {median(prompt):.2f} mm, range {min(prompt):.2f}-{max(prompt):.2f} mm (includes up to one frame of motion past the threshold)")
    print("scroll engage — centroid displacement when scroll phase 1 appears (two fingers):")
    for nm, t, d in sr:
        print(f"  {nm:18s} +{t:6.0f} ms after 2-finger contact, |d| = {d:.2f} mm")
    slow = [d for nm, t, d in sr if nm != "scroll2_flick"]
    print(f"  median |d| = {median([d for _, _, d in sr]):.2f} mm ; slow scrolls only median = {median(slow):.2f} mm, range {min(slow):.2f}-{max(slow):.2f} mm (flick values overshoot by one frame of motion)")
    print("two-finger contacts with NO scroll phase 1 (taps / clicks):")
    for nm, t, d in tr:
        print(f"  {nm:18s} dur {t:5.0f} ms, max |d| = {d:.2f} mm")

    # 5
    ct = click_timing(cap)
    print("\n## 5. click timing (contact change -> button event; holds)")
    print("| step | event | fingers | since n-change ms | hold ms | until n-change ms |")
    print("|---|---|---|---|---|---|")
    for r in ct:
        hold = round(r["until_change"]) if r["ev"].startswith("hold") else "-"
        print(f"| {r['step']} | {r['ev']} | {r['fingers']} | {r['since_change']:.0f} | {hold} | {r['until_change']:.0f} |")

    print("\n## 6. guide steps in capture")
    for r in cap.notes:
        if r.get("note") == "step_done":
            print(f"  step {r.get('step'):2d} {r.get('id'):18s} skipped={r.get('skipped')}  t={(r['t'] - cap.t0) / 1e9:7.1f}s")


if __name__ == "__main__":
    main()
