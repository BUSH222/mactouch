# Mapping spec — Magic Trackpad 2 (BT `0x31`) → gesture → Windows output

Status legend used throughout:

| tag | meaning |
|---|---|
| **KNOWN** | from the device protocol as documented by Linux `hid-magicmouse` / `imbushuo` / `vitoplantamura`, and/or from this Mac's own preference values |
| **MEASURED** (vector) | produced by the conformance vectors in this repo (`data/synth/`, 14 scenarios, 2009 frames, all round-trip) |
| **FITTED** | measured on macOS with the guided capture of 2026-12-17 (`data/sessions/guided-20261217-164451.jsonl`, `analysis/fit_macos_gains.py`) — see §3.3 |
| **TO VERIFY** | behaviour that could not be observed on this session and must be confirmed on Windows (the only remaining such items are in §1.1, about raw report bytes that macOS does not expose) |

---

## 1. Report layout — input report `0x31` (Bluetooth; `0x02` over USB)

Evidence: Linux `drivers/hid/hid-magicmouse.c` (`TRACKPAD2_BT_REPORT_ID 0x31`: "four bytes of
prefix, and N*9 bytes of touch data"; `TRACKPAD2_USB_REPORT_ID 0x02`: twelve-byte prefix, same
9-byte touches), `imbushuo` commit `734b084` (`HOFFSET_TYPE_BTH_5 = 2*sizeof(USHORT)`,
`FSIZE_TYPE5 = 9`, `BOFFSET_TYPE5 = 1`), `vitoplantamura` `AppleDefinition.h`
(`TRACKPAD_FINGER_TYPE5`). The vectors in `data/synth/` were encoded from this table and decoded
back with `analysis/tp2.py` — every field round-trips exactly (**MEASURED**).

```
report 0x31 (Bluetooth), length = 4 + 9·N  bytes,  N = 0…15  (15 = Linux npoints limit)

byte 0       0x31                            report id
byte 1       bits 0-3  clicks                physical-click state (bit 0 = button pressed)
             bits 6-7 timestamp[1:0]         low 2 bits of the 12-bit device timestamp
byte 2       timestamp[7:2]
byte 3       timestamp[17:10]                (device counter; unit unknown — the OS side
                                              re-stamps every report on arrival)
then N × 9-byte touch records:

  t0   x[7:0]
  t1   x[12:8]  in bits 0-4      |  ybits[2:0]  in bits 5-7
  t2   ybits[10:3]
  t3   ybits[12:11] in bits 0-1  |  state in bits 6-7  (0x80 = touching, 0xC0 = lift/end,
                                                        0x40 / 0x00 = not touching)
  t4   touch_major   (ellipse, 0-255)
  t5   touch_minor   (ellipse, 0-255)
  t6   size          (0-255)
  t7   pressure      (0-255)
  t8   id[3:0]       finger tracking id 0-15
       orient[2:0]   bits 5-7 = orientation + 4   (0 = neutral, step 22.5°)

decode:
  x     = sign_extend_13(xbits)          xbits = t0 | (t1 & 0x1F) << 8
  y     = -sign_extend_13(ybits)         ybits = (t1 >> 5) | t2 << 3 | (t3 & 3) << 11
  state = t3 & 0xC0
  id    = t8 & 0x0F
  orient= (t8 >> 5) - 4
```

Worked example (from `data/synth/reports-right_drag_tap.jsonl`, frame at t = 267 ms, two
fingers dragging down-right; decode it yourself: `python3 analysis/tp2.py ... --limit 30`):

```
31 00 9a02 | ba 9f 02 80 14 12 0c 3c 81 | 22 81 02 80 14 12 0c 3c 82
│  │  └──┘    │  │  │  │  │  │  │  │  │    │  │  │  │  │  │  │  │  │
│  │   ts     t0 t1 t2 t3 t4 t5 t6 t7 t8   t0 t1 t2 t3 t4 t5 t6 t7 t8
│  └ clicks = 0x00 & 0x0F = 0
└ report id 0x31
timestamp: ts = (0x00 >> 6) | (0x9a << 2) | (0x02 << 10) = 616 + 2048 = 2664
touch 1: xbits = 0xba | (0x9f & 0x1f) << 8 = 0x1fba  → sign_extend_13 = -70
         ybits = (0x9f >> 5) | 0x02 << 3 | 0 = 20      → y = -20
         state = 0x80 & 0xC0 = 0x80 (touching), id = 0x81 & 0x0F = 1,
         orient = (0x81 >> 5) - 4 = 0, major = 0x14, minor = 0x12, size = 0x0c, pressure = 0x3c
touch 2: xbits = 0x22 | (0x81 & 0x1f) << 8 = 0x0122  → +290
         ybits = (0x81 >> 5) | 0x02 << 3 | 0 = 20      → y = -20
         state 0x80, id 2, orient 0, same ellipse/size/pressure bytes
```

(That frame is deterministic output of the generator: two fingers at x = −70 and +290 units,
y = −20, i.e. −180 + 110 and 180 + 110 in the scripted drag.)

### 1.1 Field notes and unknowns

- `clicks`: Linux reads `clicks = data[1]` and reports `BTN_MOUSE = clicks & 1`; the high nibble
  holds timestamp bits, so the click field is `data[1] & 0x0F` (**MEASURED** round-trip; bit 0
  is the physical click). Whether bits 1-3 carry anything else (force-second-stage? right
  button?) is **TO VERIFY** — the pad has a single physical switch.
- `state`: Linux' TP2 path: `down = (state == 0x80)`. `vitoplantamura`'s TYPE5 handler derives
  `TipSwitch = (State & 0x4) && filtering_logic` from a 3-bit state field that includes bit 5,
  and applies palm rejection via the finger classification (`fingerID`). The synthetic vectors
  use `0x80` for touching and `0xC0` for the lift frame; **real** devices also show in-range /
  near-field states in the upper bits (**TO VERIFY** with a real capture: look for touches with
  state ≠ 0x80/0xC0 and `size`/`press` near zero — those are hover/approach, not contacts).
- `pressure` (t7) exists only for the TP2; the Linux driver exports it as `ABS_MT_PRESSURE`.
  macOS' force-click stages are not visible in this byte (macOS gets them from the force
  sensors through its own driver).
- `id` is a 4-bit tracking id; reuse order across frames is device-defined. Treat ids as
  opaque and do light nearest-neighbour association instead of trusting them across long
  gaps (**TO VERIFY** in capture).
- `0xF7` double reports: if `data[0] == 0xF7`, then `data[1]` is the byte length of the first
  wrapped report and two reports follow back to back (Linux). Decoder handles it.
- USB vs BT: USB uses report `0x02` with a 12-byte prefix; the touch records are identical
  (Linux). On macOS the device is on BT today (MAC `18:7E:B9:6A:0F:0A`).

### 1.2 Coordinates and units

| quantity | value | source |
|---|---|---|
| X raw range | −3678 … 3934 | Linux `TRACKPAD2_MIN_X/MAX_X`; `imbushuo`: same |
| Y raw range | −2479 … 2586 (`imbushuo`) / −2478 … 2587 (Linux) | both agree to ±1 |
| X physical | 160.0 mm → **47.575 units/mm** | Linux `TRACKPAD2_DIMENSION_X` |
| Y physical | 114.9 mm → **44.084 units/mm** | Linux `TRACKPAD2_DIMENSION_Y` |
| origin | centre of the pad; x right positive; y **up** positive after the negation in the decode | Linux sign handling |
| normalised | nx = (x − X_MIN)/(X_MAX − X_MIN), ny = (y − Y_MIN)/(Y_MAX − Y_MIN) ∈ [0,1] for on-pad touches | `analysis/tp2.py` |
| representable decoded range | x ∈ [−4096, 4095], y ∈ [−4095, 4096] (13-bit two's complement; y stored negated) | **MEASURED** boundary vectors `edge_codes` |

The 13-bit limits matter for the Windows decoder: clamp/validate before scaling; 15 touches ×
9 bytes + 4 = 139 bytes is the maximum report the driver must accept (the `0x31` report may
arrive with any N from 0 to 15).

---

## 2. Ground truth of "what macOS did" on this machine

Collected 2026-12-16 from this iMac (`data/macos-prefs.txt`, full dump):

| setting | value | meaning |
|---|---|---|
| `com.apple.AppleMultitouchTrackpad.Clicking` / `…BluetoothMultitouch.trackpad.Clicking` | **0** | tap-to-click is **off**, and this is the intended configuration: the user does not want tap gestures on this trackpad (stated 2026-12-17). Confirmed by the guided session: 5 one-finger taps, 5 two-finger taps and 2 one-finger tap-hold-drags produced **no** macOS click events |
| `TrackpadRightClick` | 1 | secondary click enabled |
| `com.apple.trackpad.enableSecondaryClick` (currentHost) | 1 | secondary click enabled |
| `TrackpadMomentumScroll` / `com.apple.trackpad.momentumScroll` | 1 | momentum scrolling on |
| `com.apple.trackpad.scrollBehavior` | 2 | natural scrolling — **FITTED**: finger up → `ptAxis1 < 0` (content follows the fingers) in 459/459 samples; finger right → `ptAxis2 > 0` in 424/424 |
| `TrackpadHorizScroll` | 1 | horizontal scroll on |
| `TrackpadThreeFingerDrag` | 0 | three-finger drag off (out of v1 scope) |
| `DragLock` / `Dragging` | 0 | drag lock off, "dragging without drag lock" |
| `ActuateDetents` / `ActuationStrength` | 1 / 0 | haptic detents on, default strength |
| `FirstClickThreshold` / `SecondClickThreshold` | 0 | default click pressure |
| `ForceSuppressed` | 0 | force click enabled |
| `com.apple.trackpad.threeFingerTapGesture` / `twoFingerDoubleTapGesture` | 0 / 0 | off |
| `com.apple.trackpad.pinchGesture` / `rotateGesture` | 1 / 1 | on (out of v1 scope) |
| `swipe` / `Mission Control` 3-4 finger swipes | `…SwipeGesture = 2` | on (out of v1 scope) |

Source of all rows: `defaults -currentHost read -g`, `defaults read
com.apple.AppleMultitouchTrackpad`, `defaults read
com.apple.driver.AppleBluetoothMultitouch.trackpad` — captured in `data/macos-prefs.txt`.

Note: `Clicking = 0` is deliberate — **tap gestures are out of scope for this project.** The
recognizer defaults to `tap_to_click=False` and then implements none of: 1-finger tap click,
2-finger tap right click, 1-finger tap-hold-drag, 2-finger tap-hold right-drag. The guided
session confirmed what macOS does in that configuration (2026-12-17 capture):
one-finger taps → nothing; two-finger taps → only `scroll` mayBegin/cancel pairs, no click;
one-finger hold-and-drag → plain pointer motion; two-finger hold-and-drag without a physical
click → **scroll** (macOS scrolls; it does not right-drag). The right-click-and-drag gesture is
therefore the **two-finger physical click + drag** (see §3.2 rows 7 and 9) — measured and
confirmed in steps `click2`, `drag2_right` (attempt 1) and `click2_drag_right` (attempt 2).
The tap-enabled branch is kept in the recognizer behind `tap_to_click=True` for completeness
but is *not* part of the target behaviour.

---

## 3. Recognizer — the macOS-shaped state machine (v1 scope)

Inputs per frame: number of touching fingers `n` (state == 0x80), centroid `(cx, cy)` in mm
(mean of touching fingers, pad-relative), per-finger ids, physical-click bit `click`.
All timers are in ms. The constants below were fitted from the first guided session
(`data/sessions/guided-20261217-164451.jsonl`, 301 s, 5886 MT frames, 9804 CG events, Tap to
click OFF) with `analysis/fit_macos_gains.py` (output kept in `data/sessions/last-fit.md`).
The reference implementation is `analysis/recognizer.py` with these values as its `DEFAULTS`
and `tap_to_click=False`; `analysis/test_recognizer.py` checks it on the 14 scripted vectors
plus 27 extra cases (tap-off and tap-on variants) — all OK.

### 3.1 Global structure

Target configuration: **`tap_to_click = False`** (Tap to click off; no tap gestures wanted).

```
fingers land ──▶ PENDING   driver = the TOPMOST finger (largest MT y = nearest the top edge of
   │                         the pad); anchor = the driver's position at that moment
   ├─ driver moved > 0.85 mm from its anchor and no click ──▶ MOVE: pointer follows the DRIVER
   │                                                          only, gain g(v), dy = -g·Δy_mm
   ├─ ≥ 2 fingers moving concurrently (each EMA speed > 5 mm/s and > 0.5 mm from its landing),
   │  no button held ──▶ SCROLL: pointer frozen; WHEEL/HWHEEL from the centroid of the scrolling
   │                      fingers × g_s(v); momentum when the last finger lifts (speed ≥ 80 mm/s);
   │                      ends (phase 4) when < 2 of those fingers remain ──▶ PENDING, anchored
   │                      on the remaining driver (resumes at once, no deadband pause)
   ├─ click 0→1 (any time) ──▶ button = LEFT if 1 finger is down, RIGHT if ≥ 2 fingers are down;
   │                      LDOWN/RDOWN at the click edge (a running scroll is ended), moves
   │                      become drag moves, LUP/RUP at click 1→0 (11–45 ms before the fingers
   │                      lift); a held button blocks the scroll gate.  Staggered fingers
   │                      (right_click_delay_ms, 200 ms placeholder — macOS allows a small
   │                      delay between the two fingers): a click pressed with ONE finger that
   │                      landed ≤ delay ago is decided later — a second finger landing before
   │                      t_land + delay makes it RDOWN (at that frame); otherwise LDOWN at
   │                      t_land + delay, or LDOWN+LUP at the click release if released sooner
   ├─ driver lifts ──▶ the next-topmost finger becomes driver, anchored at its position (no jump)
   ├─ a finger lands ABOVE the driver ──▶ it becomes driver, anchored at its landing point
   │                      (no jump); a finger landing BELOW the driver is ignored for the pointer
   └─ lift with no click and no movement ──▶ nothing (taps are inert in the target configuration)

n ≥ 3 fingers while PENDING/MOVE: 'other' (no pointer motion); falls back to PENDING when ≤ 2
fingers remain.  tap_to_click = True paths (tap1/tap2/left tap-hold drag/2-finger tap-hold right
drag) remain behind the flag and are NOT part of the target configuration.
```

**Pointer finger = the TOPMOST finger (2026-12-18, from the `--guide-ambiguous` session — supersedes
both earlier rules).** The cursor is driven by ONE finger: the one with the largest MT y (the
finger nearest the top edge of the pad). Which finger landed first or last is irrelevant. Evidence
(`analysis/check_ambiguous_model.py` on `data/sessions/guided-ambiguous-20261218-150756.jsonl`):
over the 81 time bins (100 ms) where the candidate fingers' motions were distinguishable, the
cursor delta matched the topmost finger with mean |error| 4.0 px (median 1.6) versus 7.2 (newest),
7.3 (leftmost), 19.7 (rightmost), 19.9 (oldest), 23.0 (lowest). Step-by-step cases:

- a01: finger A moving, finger B lands below and moves 35.8 mm alone → **cursor Δ(0, +1) px**, no
  scroll events — a non-topmost finger moving alone is ignored;
- a02: finger A moving, B lands (still), A moves 45.7 mm → cursor follows A (Δ +130, −29 px);
  only `scroll mayBegin/cancelled` with zero deltas (no scroll);
- a05/a06/a07 (1-finger click-drag, second finger lands): the cursor follows whichever finger is
  topmost — a05 new finger is above → it drags (Δ −520 px); a06 new finger lands above and stays
  still → cursor frozen while the old finger moves; a07 the new finger lands 3.4 mm *below* → the
  old (topmost) finger keeps dragging (fit 4.91 px/mm R² 0.88 vs 3.91 R² 0.23 for the new one);
- a09 (2-finger right-drag, 3rd finger lands, one original lifts, 3rd finger moves 52.7 mm): the
  3rd finger is below the topmost → ignored (cursor Δ +2, −2 px);
- a15 (quick 2-finger click; 3rd finger lands; one original lifts; 3rd finger moves): the 3rd
  finger is now the topmost → cursor follows it (Δ −238 px, 6.0 px/mm).

Driver changes never move the pointer: the new driver is anchored at its position and the next
delta is emitted from there. When two fingers have the same y, ties go to the finger that landed
first, then the smaller id.

**Scroll gate: two fingers moving at the same time, no landing-time window (2026-12-18).** With no
button held, scroll begins when at least two fingers are moving concurrently — each with EMA
speed > `v_scroll_mm_s` = 5 mm/s and displacement from its own landing > `s_scroll_land_mm` =
0.5 mm. The landing time of the fingers is irrelevant (a03: second finger landed 2.4 s after the
first; a12/a13: after 0.25 s / 0.6 s pauses — all scrolled; measured scroll onset in the classic
session sits at 0.9–1.9 mm centroid displacement, consistent). A single moving finger with
another still does NOT scroll (a01/a02). Once scrolling, fingers added mid-scroll do not change
the scroll centroid (a10) and the scroll ends only when fewer than two of the scrolling fingers
are left (phase 4). After a scroll ends by lifting one finger, the pointer resumes with the
remaining driver, anchored, without a deadband pause (a11: first move 56 ms after the lift, after
0.73 mm of finger motion, at 4.49 px/mm). During a held click (drag) the gate never fires
(a05–a07: no scroll events with both fingers moving).

Tap-mode classification (tap1/tap2/tap-hold drags, only with `tap_to_click = True`) still uses
`t_join_ms` = 150 ms to decide whether two fingers count as a two-finger tap.

Note on MT identity: in MTTouch, `pathIndex` (offset 16) is the stable tracking id and is what
the recognizer uses as finger id; `fingerID` (offset 24) changes between frames for the same
finger (1→3 while pathIndex stayed 1) and must not be used as a key.

### 3.1.1 The open semantic questions, answered by the 2026-12-17 session

| question | answer (measured) |
|---|---|
| Does a two-finger tap-hold-drag without a physical click right-drag on macOS? | **No** in this configuration: with Tap to click off, two fingers held and moved (no press) produced **scroll** episodes only (`drag2_right` attempts 2–4: 6 scroll episodes; no rdown). Right-drag requires the physical two-finger click. |
| Does a two-finger physical click + motion produce a right-drag? | **Yes**: `drag2_right` attempt 1 (rdown 113 ms after two-finger contact → 83 rdrag events → rup 23 ms before lift) and `click2_drag_right` attempt 2 (rdown 102 ms after contact → 72 rdrag → rup 22 ms before lift). No context menu appeared on release. |
| Does a quick two-finger tap do anything with Tap to click off? | **No click events** — only `scroll` phase `mayBegin (128)` then `cancelled (8)` around each contact (`tap2`: 5 attempts). |
| Pointer freeze while two fingers are down and scrolling? | **Yes**: 0 `move`/`ldrag` events in every scroll episode of `scroll2_slow` / `scroll2_flick` / `scroll2_horiz`; single-finger slides (`scroll1`) produced 0 scroll events and 263 moves. |
| Scroll direction (natural) | **Measured**: finger up (Δy > 0) → `ptAxis1 < 0` in 459/459 samples (`scroll2_slow`, `scroll2_flick`); finger right (Δx > 0) → `ptAxis2 > 0` in 424/424 samples (`scroll2_horiz`). |
| Scroll vs click arbitration | scroll begins at 0.90–1.91 mm centroid displacement; if the physical two-finger click arrives while a scroll is running, macOS ends the scroll (`phase 4`) and emits `rdown` (`click2` attempt 1). |
| A finger lands while another finger is already moving the pointer (or while a click is held) | **No longer "newest" or "ignored": the pointer follows the TOPMOST finger** (2026-12-18 ambiguous session, §3.1.2); a finger landing above the driver takes over anchored at its landing point, a finger landing below is ignored; no jump either way. |
| What does the physical click look like in time? | `ldown`/`rdown` come 55–338 ms after finger contact (that is the user's press latency, not a system constant); hold 135–191 ms; `lup`/`rup` 11–45 ms **before** the finger leaves. |

### 3.1.2 The 2026-12-18 `--guide-ambiguous` session

File `data/sessions/guided-ambiguous-20261218-150756.jsonl` (7,661 MT frames, 8,481 ev events,
16 steps; analysis `data/sessions/last-ambiguous.txt`; model check
`analysis/check_ambiguous_model.py`). The user made one or two accidental clicks during
hold-and-release steps; they do not affect the pointer questions below.

| step | what was done | result (measured) | conclusion |
|---|---|---|---|
| a01 | 1 finger moving → 2nd lands below, moves alone 35.8 mm | cursor Δ(0, +1) px; no scroll events | non-topmost finger moving alone → ignored |
| a02 | 1 finger moving → 2nd lands (still) → old finger moves 45.7 mm | cursor follows old finger (Δ +130, −29); scroll only mayBegin+cancel | topmost keeps the pointer; no scroll |
| a03 | 1 finger moving → 2nd lands 2.4 s later → both slide | cursor frozen; 74 scroll events (ptAxis1 −168) | scroll needs no landing-time window |
| a04 | 2nd lands → both still | nothing | — |
| a05 | 1-finger drag → 2nd lands (above), moves −72 mm | cursor follows new finger (Δ −520 px) | topmost rule holds during drags |
| a06 | 1-finger drag → 2nd lands above (still) → old moves −61.8 mm | cursor frozen (Δ −17 px) | stationary topmost holds the pointer |
| a07 | 1-finger drag → 2nd lands 3.4 mm below → both move | cursor follows old/topmost finger (4.91 px/mm, R² 0.88) | topmost beats "newest" |
| a08 | 2-finger click → 3rd finger → lift one original | no cursor motion; rdown/rup normal | no jump (all still) |
| a09 | 2-finger click held → 3rd finger → lift one original → move the 3rd 52.7 mm | cursor Δ(+2, −2) px; rdrag events flat | 3rd finger below topmost → ignored |
| a10 | 2-finger scroll → 3rd finger lands mid-scroll | scroll continues, rate unchanged | added finger does not dilute the scroll centroid |
| a11 | 2-finger scroll → lift one finger, other keeps sliding | phase 4 at lift; first move 56 ms later after 0.73 mm; 4.49 px/mm | pointer resumes anchored, no deadband pause |
| a12/a13 | finger 1, pause 0.25 s / 0.6 s, finger 2, both slide | scroll (ptAxis1 267 / −360) | again: no join window for scroll |
| a14 | 1 finger moving → 2nd lands → 0.4 s → both slide | scroll starts 34 ms after the 2nd finger moves | scroll pre-empts an active pointer move |
| a15 | quick 2-finger right-click → 3rd finger → lift one original → move the 3rd | cursor follows the 3rd finger (topmost, Δ −238 px, 6.0 px/mm) | pointer = topmost |

Whole-file check: the recognizer reproduces the real cursor with mean |error| 4.5 px per 100 ms
bin (median 2.5, p90 9.3, 1 of 182 bins > 25 px). The 2026-12-17 fitted gains were re-checked
on this session and are unchanged.

### 3.2 Gesture → macOS event → Windows output table

This table is executable: `analysis/recognizer.py` implements it (all constants live in one
`DEFAULTS` dict) and `analysis/test_recognizer.py` asserts the expected output stream on all 14
scripted vectors in the target configuration (`tap_to_click=False`: `tap1`/`tap2` must be silent,
`right_drag_tap` must scroll, `left_drag_tap` must only move), on the 4 tap-on variants, and on
27 hand-built edge cases (topmost-driver cases, staggered lift + jitter, single-finger tap, two-finger hold-release,
second finger joining a moving finger → scroll, two fingers held then moved → scroll, physical
click with 1 / 2 fingers, in both configurations) — `data/synth/RECOGNIZER_TEST.txt` holds the
result (all OK). The synthetic vectors are still the pre-fit layout: numbers like the rdown
latency of a vector reflect the scripted gesture, not macOS. What macOS actually does is in the
"status M" column, measured in the 2026-12-17 session.

Windows output is the `SendInput` stream (see `RESEARCH.md` §4.3). "PRESS"/"RELEASE" mean
`MOUSEEVENTF_LEFTDOWN/UP` or `RIGHTDOWN/UP`.

Status column: **M** = measured in the 2026-12-17 guided session (macOS ground truth in `ev`+`mt`),
**n/a** = not applicable because tap gestures are disabled in the target configuration.

| # | gesture (evidence in the `0x31` stream) | macOS behaviour (`ev` ground truth) | Windows output | status |
|---|---|---|---|---|
| 1 | 1 finger touching, moving; no click; displacement ≥ 0.85 mm | pointer motion, gain g(v) px/mm | `MOUSEEVENTF_MOVE` relative, **dx = +g(v)·Δx_mm, dy = −g(v)·Δy_mm** (MT contact y is up-positive, screen/Windows y is down-positive; measured corr on `move1`: x +0.915 (n=384), y −0.846 (n=265)), fractional remainder kept; EPP off / neutralised | **M** (fit §1: 1169 windows over 7 steps) |
| 2 | 1 finger, no motion, no click, lift + release | nothing at all (tap is inert) | nothing | **M** (`tap1`: 5 taps, 0 events; `drag1_tap`: hold-and-drag = 222 plain `move` events, no `ldown`) |
| 3 | 1 finger, `click` 0→1 while n==1 | `ldown` at the click edge; `lup` at click 1→0 | `LEFTDOWN` / `LEFTUP` | **M** (`click1` ×3: ldown 124–338 ms after contact, hold 157–191 ms, lup 22–45 ms before lift) |
| 4 | 1 finger, `click`==1, centroid moving | left drag (`ldrag` with dx/dy) | moves while button down (same gain g(v)) | **M** (`click1_drag` ×2: ldown 113–158 ms after contact, 187 ldrag events, lup 11 ms before lift) |
| 5 | 1 finger, held, no click, then drag | pointer moves only — no button, no drag | moves only | **M** (`drag1_tap` ×2) |
| 6 | 2 fingers, no motion, no click, lift | nothing but `scroll mayBegin(128)`/`cancelled(8)` pairs | nothing | **M** (`tap2`: 5 attempts) |
| 7 | 2 fingers, `click` 0→1 (no motion) | **right click**: `rdown` at the click edge, `rup` at release | `RIGHTDOWN` / `RIGHTUP` | **M** (`click2` ×4: rdown 55–327 ms after 2-finger contact, hold 135–191 ms, rup 11–22 ms before lift) |
| 8 | 2 fingers held and moved, **no** click | **scroll** (not right-drag); right-drag requires the physical click | — (same as #10) | **M** (`drag2_right` attempts 2–4) |
| 8b | 1 finger moving, 2nd lands **below** it and moves alone | pointer keeps following the topmost finger; no scroll | nothing for the new finger | **M** (`a01` 2026-12-18) |
| 8c | 1 finger moving, 2nd lands **above** it | the new (topmost) finger takes the pointer, anchored; no jump | moves from the new finger's landing position | **M** (`a05`, `a15`) |
| 9 | 2 fingers + `click`==1 + centroid moves | **right drag**: `rdown` at click edge (any active scroll is ended), `rdrag` while moving, `rup` at click release | `RIGHTDOWN`, moves with g(v), `RIGHTUP` | **M** (`drag2_right` attempt 1, `click2_drag_right` attempt 2: rdown 102–113 ms after 2-finger contact, 72–83 rdrag events, rup 22–23 ms before lift) |
| 10 | ≥ 2 fingers moving concurrently (each EMA speed > 5 mm/s, > 0.5 mm from landing; any landing times), no click | two-finger scroll; pointer frozen; `fixAxis` line deltas at 60 Hz, `ptAxis` = 10.06 × lines; scroll centroid = the scrolling fingers (a 3rd finger added mid-scroll does not change it) | `MOUSEEVENTF_WHEEL` / `HWHEEL`, wheel units = −3.976·g_s(v)·Δmm (sign: finger up → negative WHEEL; finger right → negative HWHEEL), fractional remainder kept | **M** (fit §2: 16 episodes; power fit 1.228·v^0.378 px/mm; sign 459/459 and 424/424) |
| 11 | fingers lift after #10, centroid speed ≥ 80 mm/s | momentum phase 18 ms after the `phase 4` end event: starts at 1.05–1.26 × the last scroll delta, decays (λ_fit 4.30 1/s on |pt| ≥ 8, stretched; model λ = 3.90) over 1.23–1.32 s (2690–3288 px), ends at ≈1 px/frame | continued `WHEEL` units = −3.976·(decaying px rate); 60 Hz ticks | **M** (fit §3: 3 flick segments) |
| 12 | 3 fingers | not exercised in a meaningful way (only transient classifier ghosts) | nothing | out of v1 scope |

### 3.3 Fitted curves and constants (2026-12-17 guided session)

All numbers below come from `data/sessions/guided-20261217-164451.jsonl` via
`analysis/fit_macos_gains.py` (full output: `data/sessions/last-fit.md`). Finger mm use the
normalised MT coordinates scaled to the pad's physical 160.0 × 114.9 mm — the same physical
frame the Windows decoder's calibration gives (§1.2). (Note: the MT `ax`/`ay` "absolute" fields
are on a different scale — measured 152.25 × 101.3 mm per normalised unit, i.e. 0.95× / 0.88×
of 160/114.9 — they were not used.)

**Pointer gain g(v)** — cursor px per finger mm, vs finger speed (mm/s). Sign (verified on the
`move1` step, 402 samples): `dx = +g·Δx_mm`, `dy = −g·Δy_mm` — finger up gives a **negative**
screen Δy (screen y is down-positive; correlation of finger Δy with cursor CG Δy is −0.846,
x +0.915; `last-fit.md` sign check). Windowed medians
(3 motion events, ≥ 0.3 mm displacement, screen edges excluded), n = 1169 windows from steps
`move1`, `move1_fast`, `scroll1`, `drag1_tap`, `click1_drag`, `drag2_right`, `click2_drag_right`
(move, ldrag and rdrag events pooled; checked separately at 20–200 mm/s with per-event windows
they agree: move 6.34, ldrag 7.70, rdrag 6.79 px/mm — drags use the same gain):

| finger speed mm/s | n | median px/mm | p25 | p75 |
|---|---|---|---|---|
| 0–15 | 56 | 3.61 | 2.88 | 4.96 |
| 15–30 | 139 | 4.75 | 3.87 | 5.27 |
| 30–50 | 312 | 5.61 | 4.96 | 6.41 |
| 50–80 | 359 | 6.84 | 5.91 | 7.71 |
| 80–120 | 170 | 8.17 | 6.81 | 9.48 |
| 120–180 | 82 | 11.77 | 10.61 | 16.50 |
| 180–270 | 12 | 15.78 | 11.85 | 21.62 |
| 270–400 | 26 | 21.31 | 19.91 | 24.75 |
| 400–600 | 13 | 26.02 | 22.84 | 29.82 |

Implementation used in `recognizer.py`: log–log interpolation between the knots
(7.5, 3.61) (22.5, 4.75) (40, 5.61) (65, 6.84) (100, 8.17) (150, 11.77) (225, 15.78)
(335, 21.31) (500, 26.02); clamped at both ends. Power approximation
**g(v) = 1.033 · v^0.495** (max |ln residual| 0.25). This is the macOS pointer speed setting of
this Mac — it is not a universal constant; re-fit if the slider moves.

**Scroll gain |g_s(v)|** — scroll px per finger mm (px = 10.06 × `fixAxis` lines), per scroll
episode (phase 1 → 4, centroid of 2 fingers from MT):

| step | axis | dur ms | finger Δ mm | mean speed mm/s | lines | px | px/mm |
|---|---|---|---|---|---|---|---|
| scroll2_slow | V | 3217 | −63.8 | 20 | 25.9 | 261 | −4.09 |
| scroll2_slow | V | 3163 | 74.9 | 24 | −29.0 | −287 | −3.83 |
| scroll2_slow | V | 1519 | −53.3 | 35 | 25.8 | 260 | −4.87 |
| scroll2_slow | V | 776 | −23.6 | 30 | 10.8 | 109 | −4.60 |
| scroll2_horiz | H | 2610 | 111.8 | 43 | 58.1 | 616 | 5.51 |
| scroll2_horiz | H | 2632 | −98.8 | 38 | −40.6 | −403 | 4.08 |
| scroll2_horiz | H | 2081 | 89.6 | 43 | 49.3 | 496 | 5.53 |
| scroll2_flick | V | 90 | 32.9 | 366 | −39.2 | −394 | −11.98 |
| scroll2_flick | V | 91 | 42.4 | 464 | −49.1 | −501 | −11.82 |
| scroll2_flick | V | 156 | 59.9 | 384 | −74.4 | −748 | −12.50 |
| drag2_right | H | 1023 | −42.5 | 42 | −11.6 | −177 | 4.17 |
| drag2_right | H | 900 | −66.1 | 73 | −33.5 | −442 | 6.68 |
| drag2_right | H | 2509 | 109.6 | 44 | 45.0 | 657 | 5.99 |
| drag2_right | H | 1013 | −64.9 | 64 | −37.8 | −380 | 5.86 |
| drag2_right | H | 293 | −32.7 | 112 | −21.3 | −209 | 6.40 |
| drag2_right | H | 551 | −5.0 | 9 | −1.5 | −15 | 3.04 |

Power fit (|Δmm| ≥ 5): **|g_s(v)| = 1.228 · v^0.378 px/mm**, floor **4.0 px/mm** (clamped at low
speed; the 9 mm/s episode shows 3.04). Per-event windows are too noisy to use (quantisation of
the 0.1-line `fixAxis` field) — episode totals are the trustworthy measure.

**Signs (measured).** Vertical: `ptAxis1 = −g_s · Δy_mm` (finger up → negative, natural);
horizontal: `ptAxis2 = +g_s · Δx_mm` (finger right → positive). In Windows wheel terms (see
§3.4): `WHEEL = +ptAxis1` (finger up → negative wheel), `HWHEEL = −ptAxis2` (finger right →
negative HWHEEL).

**Momentum** (3 flick segments, `scroll2_flick`):

| # | dur ms | λ 1/s (fit on |pt| ≥ 8) | first momentum Δ px | last scroll-phase Δ px | ratio | total px | phase-4 → momentum gap ms |
|---|---|---|---|---|---|---|---|---|
| 0 | 1267 | 4.30 | −174 | −155 | 1.12 | −2982 | 18.0 |
| 1 | 1317 | 4.24 | −196 | −187 | 1.05 | −3288 | 18.0 |
| 2 | 1233 | 4.41 | −154 | −122 | 1.26 | −2690 | 18.0 |

- **Decay is slightly stretched** (not a pure exponential). Least-squares λ on the high-amplitude
  part (|pt| ≥ 8) = 4.30 1/s (all |pt| ≥ 2: 4.53; only |pt| ≥ 20: 3.85). Empirical profile
  |pt(t)|/|pt_first| over the 3 segments: 1.00 · 0.72 · 0.55 · 0.39 · 0.25 · 0.15 · 0.09 · 0.05 ·
  0.03 · 0.02 · 0.01 at t = 0.0 … 1.0 s. The single-exponential model in `recognizer.py` uses
  **λ = 3.90 1/s**: it reproduces the measured duration (1.3 s to the 1 px/frame stop) and gives
  2671 / 3222 / 2102 px total vs the measured 2982 / 3288 / 2690 px (5–22% short); for exact
  reproduction use the profile table (equivalently d(t) = d0·exp(−(t/0.315)^1.31)).
- **Initial momentum rate = 1.12 × the last scroll-phase delta** (1.05–1.26).
- **Momentum starts** 18.0 ms after the `phase 4` (ended) event, **duration 1.23–1.32 s**,
  **total 2690–3288 px**, emitted at 60 Hz (16.7 ms), ending when the delta falls to ≈1 px/frame.
- **Start threshold** (lift centroid speed): momentum observed at 366–464 mm/s; no momentum after
  the slow scrolls (≤ 44 mm/s mean; some flicks peaked at ~110 mm/s within `drag2_right` with no
  momentum). Value used: 80 mm/s (the true threshold is only bounded to (44, 366] mm/s; a
  velocity-based threshold on the smoothed centroid velocity from MT is only an approximation —
  re-measure if it matters).

**Thresholds and timings** (fit §4, §5):

| constant | fitted value | evidence |
|---|---|---|
| pointer deadband `S_tap` | **0.85 mm** — displacement of the **driver** (topmost finger) from its anchor (range 0.41–1.71 mm at the arrival of the first `move` event over 12 single-finger contacts; includes up to one frame of overshoot) | fit §4 |
| scroll engage (v3) | **two fingers moving concurrently**: each EMA speed > `v_scroll_mm_s` = **5 mm/s** and displacement from its own landing > `s_scroll_land_mm` = **0.5 mm**. Measured phase-1 displacement in the classic session: slow/horizontal 0.90–1.91 mm (median 1.54), flick 3.65–4.55 mm (overshoot at 400 mm/s); two-finger contacts that never scrolled: max 0.28–0.56 mm (taps); ambiguous session onset speeds 5.8–29 mm/s per finger | fit §4 + 2026-12-18 session §3.1.2 |
| scroll engage `S_scroll` (tap class / pending-2 only) | **1.0 mm** — used only by the tap-on paths (tap_to_click = True); not part of the target configuration | fit §4 |
| click timing | `ldown`/`rdown` 55–338 ms after finger contact (user press latency — not a system constant); hold 135–191 ms; `lup`/`rup` 11–45 ms before the finger leaves | fit §5 |
| `T_hold`, `T_hold2`, `S_slop2`, `T_tap` | **not fitted — not applicable**: tap gestures are disabled (tap_to_click = False). The recognizer keeps provisional 350 ms / 180 ms / 1.2 mm for the optional tap-enabled mode only. | n/a |
| `T_double` | system `com.apple.mouse.doubleClickThreshold` (default 0.5 s) if a double-click interval is ever needed | not measured |
| click pressure / haptics | not reproduced in v1 (firmware detents; Windows layer can toggle them via feature reports 0x22/0x23 later) | out of v1 scope |
| `t_join_ms` | **150 ms** — join window for the tap/click class only (two fingers within 150 ms count as a two-finger tap/right-drag class when tap_to_click is on). It no longer restricts scrolling (v3: no window) | implementation choice; not fitted |

### 3.4 Scroll → wheel conversion (Windows specifics)

Measured facts about the macOS side (2026-12-17 capture):

- scroll events arrive at **60 Hz** (16.7 ms) while two fingers move, regardless of the 90 Hz
  finger frame rate;
- `fixAxis1/2` ("fixed delta") is in **lines with 0.1-line resolution**; `dAxis1/2` = rounded
  lines; `ptAxis1/2` (the pixel delta apps receive) is an integer ≈ **10.06 × fixAxis**
  (median ratio 10.06 over 383 events; 1 line = 10.06 px);
- `ptAxis` is **integers** (quantised ±0.5 px per 16.7 ms event); `fixAxis` gives the finer
  value — use `fixAxis × 10.06` when you need sub-pixel precision;
- the pointer does not move during scrolling (0 `move` events in all scroll episodes);
- `mayBegin (128)` + `cancelled (8)` pairs precede/follow contacts that do not scroll (taps,
  clicks) — they carry zero deltas and need no emulation.

Windows output:

- unit: `WHEEL_DELTA` = 120 per notch; Windows' default is 3 lines per notch → **40 units per
  line** → **`units_per_px` = 40 / 10.06 = 3.976**. (If the user sets a different lines-per-notch
  value, scale accordingly; the layer should read `SPI_GETWHEELSCROLLLINES`.)
- vertical: `mouseData = −3.976 · g_s(v) · Δy_mm` (negative for finger-up: WHEEL negative =
  scroll content up = natural, as measured); horizontal: `mouseData = −3.976 · g_s(v) · Δx_mm`
  with `MOUSEEVENTF_HWHEEL`.
- accumulate in a float, emit `int(acc)` (mouseData may be any signed int; sub-120 values give
  smooth scrolling in Chromium/Electron/Firefox and round to notches in classic controls — see
  `RESEARCH.md` §4.3), keep the fractional remainder.
- momentum: emit at 60 Hz ticks, `d = (vel_units · (1 − e^(−λ·dt)) / λ)`, `vel_units *= e^(−λ·dt)`,
  starting from `vel_units = −3.976 · g_s(v) · vy_mm · 1.12` (vy in mm/s at lift; sign as above),
  with λ = 3.90 1/s (see the note above), stop below 240 units/s.
- never emit `MOVE` in the same frame as `WHEEL`/`HWHEEL` while scrolling (pointer frozen).

---

## 4. Windows-side decoder requirements (for the step-2 implementation)

1. Accept report `0x31` (BT) and `0x02` (USB); ignore everything else but count it (`0x90`
   battery, `0xF7` double report → unwrap, feature/`0xE0`/`0x9A` status reports).
2. Validate `(len − prefix) % 9 == 0`, `N ≤ 15`, `len ≤ 139`; drop malformed frames.
3. Decode exactly as §1; verify against the conformance vectors: feed each
   `data/synth/reports-*.jsonl` line and assert equality with `data/synth/LABELS-*.json`
   (the Python validator `analysis/validate_synth.py` is the reference check: 14 scenarios,
   2009 frames, all fields).
4. Convert raw → mm with the calibrations of §1.2; keep the raw ints too for logging.
5. The device's timestamp (`ts`, 12-bit) is not used for timing; stamp with `QueryPerformanceCounter`
   at `ReadFile` completion.
6. Send the `0xF1 02 01` feature report on open if the first frames look like mouse mode /
   nothing arrives (RESEARCH §1.2).

---

## 5. The guided session — guide step → quantity → what the 2026-12-17 session returned

Run on the Mac: `./run_guided.sh` (capture tool in `--guide` mode with `mt` + `ev` + `hid`
sources on). Each press of Enter writes a `note` record `step_done` with the step id, so the
analysis can slice by step. Session file: `data/sessions/guided-20261217-164451.jsonl`
(301.4 s, 15,753 records: 5,886 `mt` frames at 89 Hz, 9,804 `ev` events, 35 key marks, 17 notes;
no `hid` records — the raw `0x31` stream is consumed by Apple's driver on macOS, see
`RESEARCH.md` §1.2; `mt` + `ev` are the ground truth).

| guide step | yields | result in this session |
|---|---|---|
| `idle` | baseline | 8.0 s, no events |
| `move1`, `move1_fast` | pointer gain g(v), deadband | 662 + 128 MT frames (90 Hz, dt median 11.2 ms); 402 + 75 `move` events; gain table in §3.3; one long circle ran into the screen edge (clamped samples excluded) |
| `tap1` | tap-to-click | Tap to click **off** → 5 taps (78–260 ms) produced **zero** events; inert |
| `click1` | physical click timing | 3 clicks: `ldown` 124 / 338 / 124 ms after finger contact, hold 157–191 ms, `lup` 22–45 ms before lift; no pointer moves |
| `click1_drag` | click-drag | 2 drags: `ldown` 113–158 ms after contact, 187 `ldrag` events, `lup` 11 ms before lift |
| `drag1_tap` | 1-finger tap-hold-drag | Tap off → 222 plain `move` events, **no** `ldown`; pointer just moves |
| `tap2` | 2-finger tap right click | 5 attempts: only `scroll mayBegin(128)` / `cancelled(8)` pairs, **no** `rdown` |
| `click2` | 2-finger physical click = right click? | **Yes** — 4 right clicks (`rdown` 55–327 ms after 2-finger contact, hold 135–191 ms, `rup` 11–22 ms before lift); no moves |
| `drag2_right` | right-drag tap-style | attempt 1 was a two-finger **physical** click-drag (rdown +113 ms after contact, 83 `rdrag`, rup 23 ms before lift, 92 mm of motion) → right drag; attempts 2–4 had no press → 6 horizontal scroll episodes (gain data) |
| `click2_drag_right` | right-drag click-style | attempt 1 is the user's accidental **1-finger left drag** (`ldown` at +10 ms, 65 `ldrag`, `lup` 33 ms before lift) — excluded from the right-drag statistics; attempt 2: two-finger physical click-drag → `rdown` +102 ms after 2-finger contact, 72 `rdrag`, `rup` 22 ms before lift |
| `scroll2_slow` | S_scroll, slow scroll gain, sign, pointer freeze | 4 vertical episodes (20–35 mm/s, 3.8–4.9 px/mm); finger up → negative; 0 moves |
| `scroll2_flick` | momentum | 3 flicks (366–464 mm/s mean, 11.8–12.5 px/mm); 3 momentum segments, λ, 18 ms gap, 1.2–1.3 s, 2690–3288 px |
| `scroll2_horiz` | horizontal gain & sign | 3 episodes (38–43 mm/s, 4.1–5.5 px/mm); finger right → positive `ptAxis2`; horizontal gain taken also from the `drag2_right` scroll episodes (42–112 mm/s, 4.2–6.7 px/mm) |
| `scroll1` | 1-finger motion never scrolls | 263 `move` events, 0 scroll events |
| `done` | end marker | — |

Re-running: `./run_guided.sh` writes a new capture and re-runs `analyze_capture.py` and
`fit_macos_gains.py`. With Tap to click off, the four tap steps (`tap1`, `tap2`, `drag1_tap`,
`drag2_right`) will again produce no clicks — that is the expected result, not a failed take.

---

## 6. Provenance of the numbers in this document

- `data/synth/VALIDATION.txt` — 14 scenarios × frames, all fields OK (encoder ↗ decoder).
- `data/synth/RECOGNIZER_TEST.txt` — 14 scripted scenarios (tap-off config) + 4 tap-on variant
  runs + 27 hand-built edge cases, all OK for the reference recognizer (`analysis/recognizer.py`
  + `analysis/test_recognizer.py`).
- `data/sessions/guided-20261217-164451.jsonl` — the first guided session (see §5).
- `data/sessions/guided-ambiguous-20261218-150756.jsonl` — the ambiguous-behaviour session
  (§3.1.2); `data/sessions/last-ambiguous.txt` — `analysis/analyze_ambiguous.py` output (per-phase
  finger displacements, `*` = topmost finger, real cursor, recognizer output);
  `analysis/check_ambiguous_model.py` — candidate-driver comparison and whole-file error.
- `data/sessions/last-fit.md` — output of `analysis/fit_macos_gains.py` on that session; every
  number in §3.3 is copied from it.
- `data/sessions/last-analysis.txt` — output of `analysis/analyze_capture.py` on that session.
- `windows/vectors.txt` — the same 2009 vectors in the flat format consumed by the C++ probe
  (`windows/mactouch_probe.cpp decode`).
- `data/synth/LABELS-*.json`, `data/synth/reports-*.jsonl` — the vectors themselves (generated by
  `capture/virtual-tp2`, offline; see README for why the live virtual device is unavailable on
  this macOS install).
- `data/macos-prefs.txt` — the macOS preference dump quoted in §2.
- `data/test_*.jsonl` — plumbing tests (event tap with synthetic clicks/scroll/momentum, guide
  mode, fabricated mt+ev for the fit code).
