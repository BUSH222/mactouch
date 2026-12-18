# verify/ — fullscreen canvas to check the recognizer + fitted gains against the real cursor

`mactouch-verify` covers the main display with a black canvas and draws a **white dot** where
the project's recognizer thinks the cursor is, driven **only** by the trackpad contact stream
(MTContact frames from MultitouchSupport — on macOS that is the packet source available for the
Magic Trackpad 2; the raw `0x31` bytes are consumed by Apple's driver, see `../RESEARCH.md` §1.2).
The real OS cursor keeps moving on its own, so the dot can be compared with it live, with it
hidden, or via the error readout in the HUD.

## Build / run

```
cd verify
swiftc -O mactouch_verify.swift -o mactouch-verify
./mactouch-verify
```

Permissions: same as `mactouch-capture` (Input Monitoring / Accessibility for the CGEventTap that
provides the physical-click state; these were granted on this Mac). Single primary display only —
view coordinates are the CGEvent global coordinates of screen 0.

## Keys

| key | action |
|---|---|
| `space` | resync the dot to the real cursor; the HUD reports the error that had accumulated (px, dx, dy) and counts resyncs |
| `c` | toggle visibility of the real OS cursor (`NSCursor.hide()` / `unhide()`) |
| `q` | spawn a random target (orange disc, r = 22 px, inside the screen margins, not under the HUD, ≥ 60 px from the real cursor); a **physical click** while the dot is inside it → HIT, target vanishes; a click elsewhere → MISS. Hits/misses counted in the HUD; two-finger (right) clicks count as clicks too |
| `[` / `]` | gain scale ×0.9 / ×1.1 (live tuning; shown in the HUD as `gain scale x…`) |
| `esc` | quit (⌘Q also works) |

The dot's colour follows the button state in real time: **white** = released, **yellow** = LEFT
button held down (one-finger physical click or drag), **red** = RIGHT button held down
(two-finger physical click or drag); it returns to white on the mouse-up event. Both colours
persist for the whole hold, not just a flash.

HUD lines: live distance between dot and real cursor (`err now`), last-resync error with its
dx/dy, resync count, gain scale, button state, target age/position or "no target", hits/misses,
MT/event-tap status.

## What it runs

`PointerRecognizer` in `mactouch_verify.swift` is a line-by-line port of
`analysis/recognizer.py` in the **target configuration** (`tap_to_click = False`, no tap
gestures — the project decision), with the fitted constants of `MAPPING.md` §3.3 hard-coded:

- deadband `s_tap` = 0.85 mm, two-finger scroll engage (used only to freeze the dot while
  scrolling) `s_scroll` = 1.0 mm;
- pointer gain table `g(v)` = (7.5, 3.61) (22.5, 4.75) (40, 5.61) (65, 6.84) (100, 8.17)
  (150, 11.77) (225, 15.78) (335, 21.31) (500, 26.02) px/mm, log-log interpolation;
- velocity smoothing 0.75/0.25 EMA on the centroid, integer emit with fractional remainder kept;
- sign convention: `dx = +g·Δx_mm`, `dy = −g·Δy_mm` (MT contact y is up-positive, screen y is
  down-positive — verified on the guided session: corr x +0.915, y −0.846);
- click state comes from the CGEventTap (`ldown`/`rdown` = down, `lup`/`rup` = up): pressed
  edge resets the emission anchor like the reference recognizer; a press is also what tests the
  target. One-finger clicks are left, two-finger clicks are right (as on macOS with Tap to
  click off), both count for the target;
- pointer finger (as in the reference, 2026-12-18 — the `--guide-ambiguous` session): the dot
  is driven by ONE finger, the **topmost finger still down** (largest MT y = nearest the top edge
  of the pad). When the topmost finger changes (a finger lands above it, or it lifts) the dot
  continues from the new finger's position — anchored, no jump. A finger landing below the
  driver and moving does not move the dot. Scroll starts when two fingers move concurrently
  (each EMA speed > 5 mm/s, > 0.5 mm from landing) with no button held; the dot then freezes and
  resumes anchored on the remaining finger when fewer than two of the scrolling fingers are left.
  The finger id is MTTouch's `pathIndex` (offset 16) — the stable tracking id; the `fingerID`
  field (offset 24) changes between frames and is not used.

Self-test (port check against the Python reference, run from the repo root):

```
python3 verify/make_selftest_frames.py                        # rebuilds verify/selftest_frames.txt, prints expected totals
./verify/mactouch-verify --selftest verify/selftest_frames.txt  # prints the Swift totals; diff them by eye or script
```

`verify/selftest_frames.txt` holds the decoded touch frames of the 14 scripted vectors. The
self-test prints, per scenario, the sums of `move` dx/dy, the number of move ops and the number
of presses produced by the Swift recognizer; they equal the Python reference's output (checked
2026-12-17: all 14 scenarios identical, e.g. `click1_drag` 101/0 with 32 moves and 1 press,
`right_drag_click` 41/−32 with 36 moves and 1 press, `edge_codes` 2239/2417).

## How to use it for tuning

1. Press `c` to hide the OS cursor, then ride the trackpad: the dot should sit under the
   fingertip-controlled pointer. Circles of increasing speed show the gain curve `g(v)`; fast
   sweeps show whether high-speed gain matches; small slow moves show the 0.85 mm deadband.
2. Press `space` to measure accumulated drift: `last resync` is the error in px.
3. Press `q` for a target: hitting small targets at random distances tests both the fine
   control (slow speeds) and the fast-motion overshoot. `[` / `]` scales the whole gain curve
   live if the dot feels too fast/slow relative to the real cursor.
4. If the dot and the arrow disagree, the first thing to trust is the guided-session numbers
   (`../data/sessions/last-fit.md`) — change the constants at the top of `PointerRecognizer` and
   rebuild; `analysis/recognizer.py` has the same table and a `selftest`-independent unit test.

## Known limits

- The canvas is a normal window at screen-saver level; the menu bar's clock/notch area is covered
  but a system alert can still appear above it. `esc` quits.
- Taps do nothing (tap_to_click = False, by design); scroll deltas are recognised (the dot
  freezes during a two-finger scroll) but nothing is scrolled on screen.
- The click edge reaches the recognizer one MT frame (≈ 11 ms) after the CGEventTap sees it —
  the hit test uses the dot position at that frame.
- On macOS the dot is fed MTContact frames, not raw `0x31` bytes; the field set is the same
  (x, y normalised→mm, contact state→touching, finger id→id) and the recognizer is the same code
  that will sit behind the Windows decoder.
