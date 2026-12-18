# fit: data/sessions/guided-20261217-164451.jsonl

mt frames: 5886   ev events: 9804   steps with a window: 16
step windows (ms): {'idle': 8010, 'move1': 12014, 'move1_fast': 11195, 'tap1': 14298, 'click1': 19474, 'click1_drag': 20486, 'drag1_tap': 35145, 'tap2': 16312, 'click2': 19575, 'drag2_right': 45989, 'click2_drag_right': 18697, 'scroll2_slow': 22815, 'scroll2_flick': 18000, 'scroll2_horiz': 21138, 'scroll1': 16898, 'done': 1372}

## 1. pointer gain g(v) — cursor px per finger mm (windowed: 3 motion events, >=0.3 mm, screen edges excluded)
| finger speed mm/s | n | median px/mm | p25 | p75 |
|---|---|---|---|---|
| 0-15 | 56 | 3.61 | 2.88 | 4.96 |
| 15-30 | 139 | 4.75 | 3.87 | 5.27 |
| 30-50 | 312 | 5.61 | 4.96 | 6.41 |
| 50-80 | 359 | 6.84 | 5.91 | 7.71 |
| 80-120 | 170 | 8.17 | 6.81 | 9.48 |
| 120-180 | 82 | 11.77 | 10.61 | 16.50 |
| 180-270 | 12 | 15.78 | 11.85 | 21.62 |
| 270-400 | 26 | 21.31 | 19.91 | 24.75 |
| 400-600 | 13 | 26.02 | 22.84 | 29.82 |

power-law fit on the bin medians: g(v) = 1.033 * v^0.495  (max |ln residual| 0.25)
per-step median gain at 20-200 mm/s: click1_drag=7.77, click2_drag_right=6.73, drag1_tap=6.75, drag2_right=6.89, move1=6.50, move1_fast=12.11, scroll1=5.71

sign check on move1 (finger delta vs cursor delta): corr_x = +0.915 (n=384), corr_y = -0.846 (n=265)
=> screen convention: dx = +g*dx_mm (finger right -> cursor right); dy = -g*dy_mm (finger up -> negative screen dy, because MT y is up-positive and CG screen y is down-positive)

## 2. scroll gain — px per finger mm (px = 10.06 x fixAxis lines), per scroll episode (phase 1 -> 4)
| step | axis | dur ms | finger Δ mm | mean speed mm/s | lines | px | px/mm |
|---|---|---|---|---|---|---|---|
| scroll2_slow | V | 3217 | -63.8 | 20 | 25.9 | 261 | -4.09 |
| scroll2_slow | V | 3163 | 74.9 | 24 | -29.0 | -287 | -3.83 |
| scroll2_slow | V | 1519 | -53.3 | 35 | 25.8 | 260 | -4.87 |
| scroll2_slow | V | 776 | -23.6 | 30 | 10.8 | 109 | -4.60 |
| scroll2_horiz | H | 2610 | 111.8 | 43 | 58.1 | 616 | 5.51 |
| scroll2_horiz | H | 2632 | -98.8 | 38 | -40.6 | -403 | 4.08 |
| scroll2_horiz | H | 2081 | 89.6 | 43 | 49.3 | 496 | 5.53 |
| scroll2_flick | V | 90 | 32.9 | 366 | -39.2 | -394 | -11.98 |
| scroll2_flick | V | 91 | 42.4 | 464 | -49.1 | -501 | -11.82 |
| scroll2_flick | V | 156 | 59.9 | 384 | -74.4 | -748 | -12.50 |
| drag2_right | H | 1023 | -42.5 | 42 | -11.6 | -177 | 4.17 |
| drag2_right | H | 900 | -66.1 | 73 | -33.5 | -442 | 6.68 |
| drag2_right | H | 2509 | 109.6 | 44 | 45.0 | 657 | 5.99 |
| drag2_right | H | 1013 | -64.9 | 64 | -37.8 | -380 | 5.86 |
| drag2_right | H | 293 | -32.7 | 112 | -21.3 | -209 | 6.40 |
| drag2_right | H | 551 | -5.0 | 9 | -1.5 | -15 | 3.04 |

power-law fit on the episodes (|Δmm|>=5): |g_scroll(v)| = 1.228 * v^0.378 px/mm  (max |ln residual| 0.19)
signs: vertical  ptAxis1 = -g * dy_mm  (finger up -> negative) ; horizontal  ptAxis2 = +g * dx_mm  (finger right -> positive)

## 3. momentum (phase mom=1..3)
| # | dur ms | lambda 1/s (|pt|>=8) | pt_first px | last phase-2 px | ratio | total px | gap phase4->mom ms |
|---|---|---|---|---|---|---|---|
| 0 | 1267 | 4.30 | -174 | -155 | 1.12 | -2982 | 18.0 |
| 1 | 1317 | 4.24 | -196 | -187 | 1.05 | -3288 | 18.0 |
| 2 | 1233 | 4.41 | -154 | -122 | 1.26 | -2690 | 18.0 |
median lambda = 4.30 1/s  (|pt|>=2 gives ~4.5, |pt|>=20 gives ~3.85 -> slightly stretched decay; use lambda=4.30 with the profile below)

normalised decay profile |pt(t)| / |pt_first| (median over segments):
| t s | n | ratio |
|---|---|---|
| 0.0 | 3 | 1.00 |
| 0.1 | 3 | 0.72 |
| 0.2 | 3 | 0.55 |
| 0.3 | 3 | 0.39 |
| 0.4 | 3 | 0.25 |
| 0.5 | 3 | 0.15 |
| 0.6 | 3 | 0.09 |
| 0.7 | 3 | 0.05 |
| 0.8 | 3 | 0.03 |
| 0.9 | 3 | 0.02 |
| 1.0 | 3 | 0.01 |
| 1.1 | 3 | 0.01 |
| 1.2 | 3 | 0.01 |

## 4. thresholds
pointer deadband — displacement of the finger when the first move event arrives (single finger):
  move1              +   202 ms after contact, |d| = 0.49 mm
  move1_fast         +    11 ms after contact, |d| = 0.91 mm
  move1_fast         +    21 ms after contact, |d| = 1.34 mm
  move1_fast         +    10 ms after contact, |d| = 1.00 mm
  drag1_tap          +  1125 ms after contact, |d| = 0.42 mm
  drag1_tap          +  1993 ms after contact, |d| = 6.76 mm
  scroll1            +   203 ms after contact, |d| = 1.43 mm
  scroll1            +   283 ms after contact, |d| = 0.53 mm
  click1_drag        +   495 ms after contact, |d| = 0.41 mm
  click1_drag        +   473 ms after contact, |d| = 0.54 mm
  click2_drag_right  +   280 ms after contact, |d| = 0.85 mm
  click2_drag_right  +   540 ms after contact, |d| = 1.71 mm
  median |d| = 0.88 mm ; prompt responses (<1.5 s after contact) median = 0.85 mm, range 0.41-1.71 mm (includes up to one frame of motion past the threshold)
scroll engage — centroid displacement when scroll phase 1 appears (two fingers):
  scroll2_slow       +   293 ms after 2-finger contact, |d| = 1.91 mm
  scroll2_slow       +   608 ms after 2-finger contact, |d| = 1.50 mm
  scroll2_slow       +   381 ms after 2-finger contact, |d| = 0.90 mm
  scroll2_horiz      +   281 ms after 2-finger contact, |d| = 1.23 mm
  scroll2_horiz      +   314 ms after 2-finger contact, |d| = 1.32 mm
  scroll2_horiz      +   158 ms after 2-finger contact, |d| = 1.85 mm
  scroll2_flick      +    34 ms after 2-finger contact, |d| = 1.72 mm
  scroll2_flick      +    21 ms after 2-finger contact, |d| = 4.55 mm
  scroll2_flick      +    11 ms after 2-finger contact, |d| = 3.65 mm
  click2             +   146 ms after 2-finger contact, |d| = 1.73 mm
  drag2_right        +   471 ms after 2-finger contact, |d| = 4.54 mm
  drag2_right        +   124 ms after 2-finger contact, |d| = 1.58 mm
  drag2_right        +   167 ms after 2-finger contact, |d| = 1.22 mm
  median |d| = 1.72 mm ; slow scrolls only median = 1.54 mm, range 0.90-4.54 mm (flick values overshoot by one frame of motion)
two-finger contacts with NO scroll phase 1 (taps / clicks):
  tap2               dur   100 ms, max |d| = 0.37 mm
  tap2               dur   133 ms, max |d| = 0.40 mm
  tap2               dur   124 ms, max |d| = 0.29 mm
  tap2               dur   169 ms, max |d| = 0.28 mm
  tap2               dur   167 ms, max |d| = 0.56 mm
  click2             dur   315 ms, max |d| = 0.47 mm
  click2             dur   280 ms, max |d| = 0.39 mm
  click2             dur   212 ms, max |d| = 1.42 mm
  drag2_right        dur  3352 ms, max |d| = 92.41 mm
  click2_drag_right  dur  1451 ms, max |d| = 83.78 mm
  click2_drag_right  dur  2160 ms, max |d| = 115.04 mm

## 5. click timing (contact change -> button event; holds)
| step | event | fingers | since n-change ms | hold ms | until n-change ms |
|---|---|---|---|---|---|
| click1 | ldown | 1 | 214 | - | 236 |
| click1 | lup | 1 | 405 | - | 45 |
| click1 | ldown | 1 | 338 | - | 180 |
| click1 | lup | 1 | 495 | - | 22 |
| click1 | ldown | 1 | 124 | - | 179 |
| click1 | lup | 1 | 281 | - | 22 |
| click1 | hold ldown->lup | 0 | nan | 191 | 191 |
| click1 | hold ldown->lup | 0 | nan | 157 | 157 |
| click1 | hold ldown->lup | 0 | nan | 157 | 157 |
| click1_drag | ldown | 1 | 158 | - | 2373 |
| click1_drag | lup | 1 | 2520 | - | 11 |
| click1_drag | ldown | 1 | 113 | - | 2261 |
| click1_drag | lup | 1 | 2363 | - | 11 |
| click1_drag | hold ldown->lup | 0 | nan | 2362 | 2362 |
| click1_drag | hold ldown->lup | 0 | nan | 2250 | 2250 |
| click2 | rdown | 2 | 327 | - | 191 |
| click2 | rup | 1 | 0 | - | 22 |
| click2 | rdown | 2 | 135 | - | 168 |
| click2 | rup | 1 | 0 | - | 11 |
| click2 | rdown | 2 | 100 | - | 180 |
| click2 | rup | 2 | 269 | - | 11 |
| click2 | rdown | 2 | 55 | - | 146 |
| click2 | rup | 2 | 190 | - | 11 |
| click2 | hold rdown->rup | 0 | nan | 191 | 191 |
| click2 | hold rdown->rup | 0 | nan | 169 | 169 |
| click2 | hold rdown->rup | 0 | nan | 169 | 169 |
| click2 | hold rdown->rup | 0 | nan | 135 | 135 |
| drag2_right | rdown | 2 | 113 | - | 3218 |
| drag2_right | rup | 2 | 3308 | - | 23 |
| drag2_right | hold rdown->rup | 0 | nan | 3195 | 3195 |
| click2_drag_right | ldown | 1 | 10 | - | 393 |
| click2_drag_right | lup | 1 | 0 | - | 33 |
| click2_drag_right | rdown | 2 | 102 | - | 935 |
| click2_drag_right | rup | 2 | 821 | - | 22 |
| click2_drag_right | hold ldown->lup | 0 | nan | 1811 | 1811 |
| click2_drag_right | hold rdown->rup | 0 | nan | 2025 | 2025 |

## 6. guide steps in capture
  step  0 idle               skipped=False  t=    8.0s
  step  1 move1              skipped=False  t=   20.0s
  step  2 move1_fast         skipped=False  t=   31.2s
  step  3 tap1               skipped=False  t=   45.5s
  step  4 click1             skipped=False  t=   65.0s
  step  5 click1_drag        skipped=False  t=   85.5s
  step  6 drag1_tap          skipped=False  t=  120.6s
  step  7 tap2               skipped=False  t=  136.9s
  step  8 click2             skipped=False  t=  156.5s
  step  9 drag2_right        skipped=False  t=  202.5s
  step 10 click2_drag_right  skipped=False  t=  221.2s
  step 11 scroll2_slow       skipped=False  t=  244.0s
  step 12 scroll2_flick      skipped=False  t=  262.0s
  step 13 scroll2_horiz      skipped=False  t=  283.1s
  step 14 scroll1            skipped=False  t=  300.0s
  step 15 done               skipped=False  t=  301.4s
