#!/usr/bin/env python3
"""recognizer.py — reference implementation of the macOS-shaped gesture recognizer (MAPPING.md §3).

Pure state machine over decoded 0x31 frames (analysis/tp2.py). It emits an abstract Windows
output stream ("ops") so that the mapping can be unit-tested without Windows and ported 1:1
to C#/C++:

    ops:  {"op": "move", "dx": int, "dy": int}         relative pointer counts (accumulated
                                                         fraction kept internally), Windows
                                                         screen convention: +dx = right, +dy = DOWN
                                                         (MT contact y is up-positive, so
                                                         dy = -g * dy_mm)
          {"op": "ldown"} / {"op": "lup"}               left button
          {"op": "rdown"} / {"op": "rup"}               right button
          {"op": "vscroll", "d": int}                   WHEEL units (Windows convention: + = wheel
                                                         forward = view scrolls up)
          {"op": "hscroll", "d": int}                   HWHEEL units (Windows convention: + = tilt
                                                         right = view scrolls right)

Every op carries "t_ms" (relative to the first frame) and "why" (short reason tag).

POINTER FINGER (updated 2026-12-18, from the --guide-ambiguous session; MAPPING.md §3.1/§3.1.2):
the cursor is driven by ONE finger — the TOPMOST finger still down (the finger with the largest
MT y, nearest the top edge of the pad). Which finger landed first or last does not matter.
Laying a new finger down never moves the cursor: if it lands above the current driver it takes
over anchored at its landing point; a finger landing below the driver and moving is ignored for
pointer motion. When the driver lifts the next-topmost finger takes over, anchored at its
position (no jump). The click button is chosen by the TOTAL finger count (2 fingers + press =
right click).

SCROLL GATE: with no button held, scroll begins when at least two fingers move concurrently
(each EMA speed > v_scroll_mm_s = 5 mm/s and > s_scroll_land_mm = 0.5 mm from its own landing;
the fingers may have landed at any time). Scroll deltas use the centroid of those scrolling
fingers (a finger added mid-scroll does not change it); the pointer is frozen while scrolling;
scroll ends when fewer than two of those fingers remain, and the pointer then resumes anchored on
the remaining driver without a deadband pause.

TAP CLASS (tap_to_click = True only, not the target configuration): fingers landing within
t_join_ms (150 ms) of the first finger are "owned" and the owned count n_start picks the tap
class (tap1 / tap2 / tap-hold drags).

Fitted constants (MAPPING.md §3.3, from data/sessions/guided-20261217-164451.jsonl, Tap to
click OFF — which is also the target configuration: tap gestures are intentionally NOT used):

    pointer gain  g(v):  table of measured medians, log-log interpolation
                         knots: (7.5,3.61) (22.5,4.75) (40,5.61) (65,6.84) (100,8.17)
                                (150,11.77) (225,15.78) (335,21.31) (500,26.02) px/mm
                         power approximation g = 1.033 * v^0.495
    scroll gain   |g_s(v)| = max(4.0, 1.228 * v^0.378) px/mm
    scroll sign   Windows WHEEL  = -units_per_px * g_s(v) * dy_mm   (finger up -> negative)
                  Windows HWHEEL = -units_per_px * g_s(v) * dx_mm   (finger right -> negative)
                  units_per_px = 40 / 10.06  (1 line = 40 wheel units = 10.06 px)
    momentum      lambda = 3.90 1/s (single-exp model matched to duration; LS fit |pt|>=8 = 4.30);
                  initial rate = 1.12 x the scroll rate at lift;
                  starts when the centroid speed at lift >= 80 mm/s; stops below 240 units/s
    scroll engage centroid displacement > 1.0 mm  (no-scroll taps <= 0.56 mm; phase 1 at 0.90-1.91 mm)
    pointer deadband   0.85 mm (first move event at 0.41-1.71 mm after contact)
"""
import math

DEFAULTS = {
    # recognition
    "tap_to_click": False,           # THIS CONFIG (Clicking=0, and the user wants no tap-to-click).
                                     # Gates: 1-finger tap click, 2-finger tap right click,
                                     # 1-finger tap-hold-drag, 2-finger tap-hold right-drag.
    "two_finger_tap_right_click": True,
    "click_two_fingers_right": True, # MEASURED: two-finger physical click -> rdown (click2),
                                     # two-finger physical click + drag -> right drag (drag2_right,
                                     # click2_drag_right)
    "right_click_delay_ms": 200.0,   # two-finger (right) click with staggered fingers: a click
                                     # pressed with ONE finger still counts as right when the
                                     # second finger lands within this delay of the first
                                     # finger's landing (macOS allows a small stagger; 0.2 s is
                                     # a placeholder until measured on macOS); 0 disables.
    "s_tap_mm": 0.85,                # pointer deadband / 1-finger slop (MEASURED 0.41-1.71 mm)
    "s_slop2_mm": 1.2,               # 2-finger tap slop (tap mode only)
    "s_scroll_mm": 1.0,              # 2-finger scroll engage (MEASURED bounds 0.56 .. 0.90-1.91 mm)
                                     # — used by the tap-on paths and the pending-2 threshold
    "v_scroll_mm_s": 5.0,           # scroll gate (2026-12-18 ambiguous session): a finger counts as
    "s_scroll_land_mm": 0.5,        # "scrolling" when its EMA speed > 5 mm/s and it has moved
                                     # > 0.5 mm from where it landed; two such fingers => scroll
                                     # (fingers may have landed at any time; a click blocks it)
    "t_hold_ms": 350.0,              # 1-finger tap-hold-drag arming (tap mode only, NOT fitted)
    "t_hold2_ms": 180.0,             # 2-finger tap-hold right-drag arming (tap mode only, NOT fitted)
    "t_join_ms": 150.0,              # fingers landing within this window of the gesture's first
                                     # finger are co-owners (count for scroll / tap / click class);
                                     # later fingers still take the cursor (see POINTER FINGER)
    # pointer scaling
    "pointer_gain_table": [(7.5, 3.61), (22.5, 4.75), (40.0, 5.61), (65.0, 6.84), (100.0, 8.17),
                           (150.0, 11.77), (225.0, 15.78), (335.0, 21.31), (500.0, 26.02)],
    # scroll scaling
    "scroll_gain_power": (1.228, 0.378),   # px/mm = a * v^p  (v = centroid speed, mm/s)
    "scroll_gain_min_px_per_mm": 4.0,
    "wheel_units_per_px": 40.0 / 10.06,    # Windows: 1 line = 40 units (3 lines/notch = 120);
                                           # macOS: 1 line = 10.06 px (measured ptAxis / fixAxis)
    "scroll_freeze_pointer": True,
    # momentum
    "momentum_enabled": True,
    "momentum_lambda": 3.90,               # 1/s (single-exponential model matched to the measured
                                           # duration; fitted LS lambda on |pt|>=8 is 4.30)
    "momentum_init_factor": 1.12,          # MEASURED 1.05-1.26 x last scroll delta
    "momentum_min_speed_mm_s": 80.0,       # bounds: no momentum <= 44 mm/s; momentum >= 350 mm/s
    "momentum_stop_speed_units_s": 240.0,  # ~1 px per 60 Hz frame
    "momentum_tick_ms": 16.7,              # macOS emits momentum at 60 Hz
    # misc
    "max_fingers_v1": 2,
}


def pointer_gain(v, cfg):
    """px per mm for finger speed v (mm/s), log-log interpolation of the measured table."""
    tab = cfg["pointer_gain_table"]
    if v <= tab[0][0]:
        return tab[0][1]
    if v >= tab[-1][0]:
        return tab[-1][1]
    for (v0, g0), (v1, g1) in zip(tab, tab[1:]):
        if v0 <= v <= v1:
            w = (math.log(v) - math.log(v0)) / (math.log(v1) - math.log(v0))
            return math.exp(math.log(g0) + w * (math.log(g1) - math.log(g0)))
    return tab[-1][1]


def scroll_gain(v, cfg):
    """px per mm for scroll speed v (mm/s): power law with measured floor."""
    a, p = cfg["scroll_gain_power"]
    return max(cfg["scroll_gain_min_px_per_mm"], a * (max(v, 1e-3) ** p))


class Recognizer:
    """Reference recognizer, model v3 (2026-12-18, from the --guide-ambiguous session).

    Pointer: driven by ONE finger — the TOPMOST finger down (largest MT y = closest to the top
    edge of the pad); see MAPPING.md §3.1.2. When the topmost finger changes (a finger lands
    above it, or it lifts) the driver switches anchored at the new driver's current position
    (no jump). Scroll: engages when at least two fingers have each moved > s_scroll_mm from
    where they landed (no time window, no button held), using the centroid of those fingers;
    it ends when fewer than two of them are left, and the pointer then resumes anchored.
    Click edges come from the physical button state (`click`)."""

    def __init__(self, cfg=None):
        self.cfg = dict(DEFAULTS)
        if cfg:
            self.cfg.update(cfg)
        self.mode = "idle"          # idle | pending | move | scroll | momentum | other
        self.n_start = 0            # gesture class at start (owned finger count 1/2; tap paths)
        self.owners = set()         # fingers that landed within t_join_ms of the first (tap class)
        self.t_first_down = None
        self.land = {}              # finger id -> (t_land_ns, (x_mm, y_mm)) while down
        self.track = None           # driver finger id = TOPMOST finger
        self.anchor = None          # driver position when it became the driver (mm)
        self.last_move = None       # driver position at the last emission (mm)
        self.prev_tpos = None       # driver position in the previous frame
        self.t_down = None
        self.origin = None
        self.disp = 0.0             # pending-2 (tap class): max owned-finger displacement (mm)
        self.d1 = 0.0               # pending-1: driver displacement from anchor (mm)
        self.armed = False
        self.held = None            # None | "left" | "right"
        self.release_on = None      # "click" | "lift"
        self.prev_click = False
        self.pending_press = False  # single-finger click edge waiting for a 2nd finger
        self.pending_deadline = 0   # ... until this time (first finger landing + delay)
        self.scroll_ids = set()     # fingers that took part in the current scroll
        self.last_c = None          # scroll centroid in the previous frame
        self.acc_x = 0.0
        self.acc_y = 0.0
        self.acc_scroll = 0.0
        self.acc_hscroll = 0.0
        self.vtx = 0.0              # smoothed driver velocity (mm/s)
        self.vty = 0.0
        self.vcx = 0.0              # smoothed scroll-centroid velocity (mm/s)
        self.vcy = 0.0
        self.vel_pts = 0.0          # momentum velocity (WHEEL units/s)
        self.speed = {}             # per-finger EMA speed (mm/s)
        self._prev_pos = None       # previous frame positions {id: (x,y)}
        self.mom_t = None
        self.t0 = None
        self.ops = []
        self._prev_t = None

    # ───────────── helpers ─────────────
    def _emit(self, t, op, why="", **kw):
        d = {"op": op, "t_ms": round((t - self.t0) / 1e6, 2), "why": why}
        d.update(kw)
        self.ops.append(d)

    def _press(self, t, button, why):
        self.held = button
        self._emit(t, "ldown" if button == "left" else "rdown", why)

    def _release(self, t, why="release"):
        if self.held:
            self._emit(t, "lup" if self.held == "left" else "rup", why)
            self.held = None
            self.release_on = None

    def _move(self, t, p, why="move"):
        """emit pointer motion from the driver finger's position p (mm)."""
        if self.last_move is None:
            self.last_move = p
            return
        speed = math.hypot(self.vtx, self.vty)
        g = pointer_gain(speed, self.cfg)
        # pointer deltas in Windows screen convention (+dy = down): the pad frame is MT
        # up-positive, so y is negated (measured: corr(finger dy, cursor dy CG) = -0.85)
        self.acc_x += g * (p[0] - self.last_move[0])
        self.acc_y += -g * (p[1] - self.last_move[1])
        self.last_move = p
        dx = int(self.acc_x)
        dy = int(self.acc_y)
        if dx or dy:
            self.acc_x -= dx
            self.acc_y -= dy
            self._emit(t, "move", why, dx=dx, dy=dy)

    def _scroll(self, t, dc, why="scroll"):
        speed = math.hypot(self.vcx, self.vcy)
        g = scroll_gain(speed, self.cfg)
        u = self.cfg["wheel_units_per_px"]
        # Windows convention: finger up (dy>0) -> WHEEL negative; finger right (dx>0) -> HWHEEL negative
        self.acc_scroll += -u * g * dc[1]
        self.acc_hscroll += -u * g * dc[0]
        d = int(self.acc_scroll)
        h = int(self.acc_hscroll)
        if d:
            self.acc_scroll -= d
            self._emit(t, "vscroll", why, d=d)
        if h:
            self.acc_hscroll -= h
            self._emit(t, "hscroll", why, d=h)

    @staticmethod
    def _centroid(pos, ids):
        ids = list(ids)
        if not ids:
            return None
        return (sum(pos[i][0] for i in ids) / len(ids), sum(pos[i][1] for i in ids) / len(ids))

    def _begin(self, t, n, c=None):
        """start (or restart) a pending gesture."""
        self.mode = "pending"
        self.n_start = n
        self.t_down = t
        self.origin = self.anchor if n == 1 else c
        self.disp = 0.0
        self.d1 = 0.0
        self.armed = False
        self.scroll_ids = set()
        self.last_c = None
        self.vcx = 0.0
        self.vcy = 0.0
        self.vtx = 0.0
        self.vty = 0.0

    # ───────────── momentum ─────────────
    def tick(self, t):
        """Call at ~60 Hz (momentum_tick_ms) to advance momentum scrolling."""
        if self.mode != "momentum":
            return
        dt = (t - self.mom_t) / 1e9
        if dt <= 0:
            return
        lam = self.cfg["momentum_lambda"]
        d = self.vel_pts * (1 - math.exp(-lam * dt)) / lam if lam > 0 else self.vel_pts * dt
        self.vel_pts *= math.exp(-lam * dt)
        self.mom_t = t
        self.acc_scroll += d
        k = int(self.acc_scroll)
        if k:
            self.acc_scroll -= k
            self._emit(t, "vscroll", "momentum", d=k)
        if abs(self.vel_pts) < self.cfg["momentum_stop_speed_units_s"]:
            self.mode = "idle"
            self.vel_pts = 0.0

    # ───────────── frame entry ─────────────
    def feed_frame(self, fr):
        """fr: decoded frame with keys t_ns, click, touches[{id,st,x_mm,y_mm}]. Returns self.ops."""
        t = fr["t_ns"]
        if self.t0 is None:
            self.t0 = t
        self.tick(t)

        cfg = self.cfg
        allt = [x for x in fr.get("touches", []) if x["st"] == 0x80]
        pos = {x["id"]: (x["x_mm"], x["y_mm"]) for x in allt}
        ids = set(pos)
        click = bool(fr.get("click"))
        dt = (t - self._prev_t) / 1e9 if self._prev_t is not None else 0.0
        self._prev_t = t

        # ── landing table and per-finger displacement from landing ──
        for i in ids:
            if i not in self.land:
                self.land[i] = (t, pos[i])
        for i in list(self.land):
            if i not in ids:
                del self.land[i]
        disp = {i: math.hypot(pos[i][0] - self.land[i][1][0], pos[i][1] - self.land[i][1][1])
                for i in ids}
        # per-finger EMA speed (0.75/0.25 per frame): a finger is "scrolling" when its speed
        # exceeds v_scroll_mm_s and it has moved > s_scroll_land_mm from where it landed
        self.speed = {i: v for i, v in self.speed.items() if i in ids}
        if self._prev_pos is not None and dt > 0:
            for i in ids:
                if i in self._prev_pos:
                    v = math.hypot(pos[i][0] - self._prev_pos[i][0],
                                   pos[i][1] - self._prev_pos[i][1]) / dt
                    self.speed[i] = 0.75 * self.speed[i] + 0.25 * v if i in self.speed else v
                else:
                    self.speed[i] = 0.0
        self._prev_pos = pos
        moved = {i for i in ids
                 if self.speed.get(i, 0.0) > cfg["v_scroll_mm_s"] and disp[i] > cfg["s_scroll_land_mm"]}

        # ── owners (tap / click class only) ──
        if self.t_first_down is None and allt:
            self.owners = set(ids)
            self.t_first_down = t
        elif self.owners:
            joiners = ids - self.owners
            if joiners and (t - self.t_first_down) / 1e6 <= cfg["t_join_ms"]:
                self.owners |= joiners
            self.owners &= ids
        owned = [x for x in allt if x["id"] in self.owners]
        n = len(owned)
        n_all = len(allt)
        c_all = self._centroid(pos, ids)

        # ── driver = the TOPMOST finger (largest MT y); ties: the one that landed first ──
        driver = max(sorted(ids), key=lambda i: (pos[i][1], -self.land[i][0])) if ids else None
        if driver != self.track:
            self.track = driver
            self.vtx = 0.0
            self.vty = 0.0
            self.prev_tpos = None      # driver switched: no cross-finger velocity spike
            if driver is not None:
                self.anchor = pos[driver]
                self.last_move = self.anchor      # anchored: the switch never moves the pointer
                self.d1 = 0.0
                if self.mode == "pending" and self.n_start == 1:
                    self.origin = self.anchor
            else:
                self.anchor = None
                self.last_move = None

        # ── click bit edges (button by TOTAL finger count: 2 fingers + press = right;
        #    a press with ONE finger is held back while that finger has just landed, to see
        #    whether a second finger lands within right_click_delay_ms of its landing) ──
        if n_all > 0 and click and not self.prev_click:
            if self.mode in ("scroll", "momentum"):
                self.mode = "idle"
                self.vel_pts = 0.0
                self.scroll_ids = set()
            right = (n_all >= 2 and cfg["click_two_fingers_right"])
            delay_ns = cfg["right_click_delay_ms"] * 1e6
            if not right and n_all == 1 and delay_ns > 0:
                t_land = max(self.land[x["id"]][0] for x in allt)
                if t - t_land <= delay_ns:
                    self.pending_press = True
                    self.pending_deadline = t_land + delay_ns
            if not self.pending_press:
                self._press(t, "right" if right else "left", "click-bit")
            self.release_on = "click"
            self.mode = "move"
            self.last_move = pos.get(self.track)
            self.armed = False
        elif (not click) and self.prev_click and self.release_on == "click":
            if self.pending_press:
                self.pending_press = False
                self._press(t, "left", "click-bit")
            self._release(t, "click-bit-up")
            if n_all > 0:
                self.mode = "move"
                self.last_move = pos.get(self.track)

        # ── deferred two-finger (right) click decision ──
        if self.pending_press:
            if click and n_all >= 2:
                self.pending_press = False
                self._press(t, "right", "click-bit")
            elif n_all == 0 or (not click) or t >= self.pending_deadline:
                self.pending_press = False
                self._press(t, "left", "click-bit")

        if n_all == 0:
            if self.mode == "pending" and cfg["tap_to_click"] and self.origin is not None:
                if self.n_start == 1 and self.d1 < cfg["s_tap_mm"]:
                    self._emit(t, "ldown", "tap1"); self._emit(t, "lup", "tap1")
                elif self.n_start == 2 and self.disp < cfg["s_tap_mm"] and cfg["two_finger_tap_right_click"]:
                    self._emit(t, "rdown", "tap2"); self._emit(t, "rup", "tap2")
            if self.mode == "scroll":
                v_mm = math.hypot(self.vcx, self.vcy)
                if cfg["momentum_enabled"] and v_mm >= cfg["momentum_min_speed_mm_s"]:
                    g = scroll_gain(v_mm, cfg)
                    u = cfg["wheel_units_per_px"]
                    self.vel_pts = -u * g * self.vcy * cfg["momentum_init_factor"]
                    if abs(self.vel_pts) >= cfg["momentum_stop_speed_units_s"]:
                        self.mode = "momentum"
                        self.mom_t = t
                    else:
                        self.vel_pts = 0.0
                        self.mode = "idle"
                else:
                    self.mode = "idle"
            if self.held and self.release_on == "lift":
                self._release(t, "lift")
            if self.mode != "momentum":
                self.mode = "idle"
            self.n_start = 0
            self.owners = set()
            self.t_first_down = None
            self.land = {}
            self.track = None
            self.anchor = None
            self.last_move = None
            self.prev_tpos = None
            self.origin = None
            self.disp = 0.0
            self.d1 = 0.0
            self.armed = False
            self.scroll_ids = set()
            self.last_c = None
            self.vtx = 0.0
            self.vty = 0.0
            self.vcx = 0.0
            self.vcy = 0.0
            self.speed = {}
            self._prev_pos = None
            self.pending_press = False
            self.prev_click = click
            return self.ops

        # ── n_all > 0 ──
        if self.mode == "momentum":
            self.mode = "idle"
            self.vel_pts = 0.0
        if self.mode == "idle":
            if n > cfg["max_fingers_v1"]:
                self.mode = "other"
                self.n_start = n
            else:
                self._begin(t, n, c_all)
        if self.mode == "other":
            if n > cfg["max_fingers_v1"]:
                self.prev_click = click
                return self.ops
            self._begin(t, n, c_all)

        # ── pending transitions ──
        if self.mode == "pending":
            elapsed_ms = (t - self.t_down) / 1e6
            if cfg["tap_to_click"] and self.n_start == 2:
                # tap-on two-finger class: hold to arm a right-drag, or move to scroll
                self.disp = max([disp[x["id"]] for x in owned] or [0.0])
                if not self.armed:
                    if self.disp > cfg["s_scroll_mm"]:
                        self.mode = "scroll"
                        self.scroll_ids = set(moved) or ids
                        self.last_c = self._centroid(pos, self.scroll_ids & ids)
                    elif elapsed_ms >= cfg["t_hold2_ms"]:
                        self.armed = True
                elif self.disp > cfg["s_slop2_mm"]:
                    self._press(t, "right", "rightdrag-hold")
                    self.release_on = "lift"
                    self.mode = "move"
                    self.last_move = pos.get(self.track)
            else:
                tp = pos.get(self.track)
                self.d1 = math.hypot(tp[0] - self.anchor[0], tp[1] - self.anchor[1]) if tp else 0.0
                if cfg["tap_to_click"]:
                    if not self.armed and elapsed_ms >= cfg["t_hold_ms"] and self.d1 < cfg["s_tap_mm"]:
                        self.armed = True
                    if self.armed and self.d1 > cfg["s_tap_mm"]:
                        self._press(t, "left", "tapdrag")
                        self.release_on = "lift"
                        self.mode = "move"
                        self.last_move = self.anchor
                if self.mode == "pending" and self.d1 > cfg["s_tap_mm"]:
                    self.mode = "move"
                    self.last_move = self.anchor

        # ── scroll gate: >= 2 fingers are moving concurrently (EMA speed > 5 mm/s and
        #    > 0.5 mm from landing each), no button / tap-drag active; no landing-time limit ──
        tap_guard = cfg["tap_to_click"] and self.mode == "pending" and self.n_start == 2
        if self.mode in ("pending", "move") and self.held is None and self.release_on is None \
                and not self.armed and not tap_guard and n_all >= 2 and len(moved) >= 2:
            self.mode = "scroll"
            self.scroll_ids = set(moved)
            self.last_c = self._centroid(pos, self.scroll_ids & ids)
            self.vcx = 0.0
            self.vcy = 0.0

        # ── scroll exit: fewer than two scroll fingers left -> pointer restarts anchored ──
        if self.mode == "scroll" and len(self.scroll_ids & ids) < 2:
            self._begin(t, 1, None)
            self.origin = self.anchor

        # smoothed velocities (mm/s)
        tp = pos.get(self.track) if self.track is not None else None
        if tp is not None and self.prev_tpos is not None and dt > 0:
            vx = (tp[0] - self.prev_tpos[0]) / dt
            vy = (tp[1] - self.prev_tpos[1]) / dt
            if self.vtx or self.vty:
                self.vtx = 0.75 * self.vtx + 0.25 * vx
                self.vty = 0.75 * self.vty + 0.25 * vy
            else:
                self.vtx, self.vty = vx, vy
        self.prev_tpos = tp
        cs = self._centroid(pos, self.scroll_ids & ids) if self.mode == "scroll" else None
        if cs is not None and self.last_c is not None and dt > 0:
            vx = (cs[0] - self.last_c[0]) / dt
            vy = (cs[1] - self.last_c[1]) / dt
            if self.vcx or self.vcy:
                self.vcx = 0.75 * self.vcx + 0.25 * vx
                self.vcy = 0.75 * self.vcy + 0.25 * vy
            else:
                self.vcx, self.vcy = vx, vy

        # emit
        if self.mode == "move":
            if tp is not None:
                self._move(t, tp, "drag" if self.held else "move")
        elif self.mode == "scroll" and cs is not None and self.last_c is not None:
            self._scroll(t, (cs[0] - self.last_c[0], cs[1] - self.last_c[1]), "scroll")
        if self.mode == "scroll":
            self.last_c = cs

        self.prev_click = click
        return self.ops


def run_frames(frames, cfg=None, tick_ms=None):
    """Convenience: frames = list of decoded frames (dicts with t_ns). Returns list of ops."""
    r = Recognizer(cfg)
    tick_ms = tick_ms or r.cfg["momentum_tick_ms"]
    prev_t = None
    for fr in frames:
        if prev_t is not None and r.mode == "momentum":
            t = prev_t + tick_ms * 1e6
            while t < fr["t_ns"]:
                r.tick(int(t))
                t += tick_ms * 1e6
        prev_t = fr["t_ns"]
        r.feed_frame(fr)
    if prev_t is not None and r.mode == "momentum":
        t = prev_t
        for _ in range(2500):
            t += tick_ms * 1e6
            r.tick(int(t))
            if r.mode != "momentum":
                break
    return r.ops


if __name__ == "__main__":
    import os
    import sys
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    if len(sys.argv) < 2:
        print(__doc__)
        raise SystemExit(0)
    import tp2
    recs = tp2.load_capture(sys.argv[1])
    frames = [f for f in tp2.hid_frames_from_capture(recs) if f.get("rid") in (tp2.RID_TP2_BT, tp2.RID_TP2_USB)]
    for o in run_frames(frames):
        print(o)
