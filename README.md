# mactouch — a macOS-feel Magic Trackpad 2 layer for Windows (Boot Camp)

A translation layer that makes the Apple Magic Trackpad 2 on Windows (Boot Camp, tested on
Tiny10 / Windows 10 LTSC 19044 x64) feel like it does on macOS: pointer driven by one finger
(topmost) with the fitted macOS gain curve, two-finger scrolling with momentum, physical
click = left, two-finger (or slightly staggered) physical click = right click / right drag.
Tap to click is off (project decision) — taps do nothing.

It consists of a small kernel filter (to get the raw multitouch stream on Windows with the
inbox Bluetooth HID stack) and a user-mode engine that runs the recognizer and emits pointer,
button and wheel input with `SendInput`.

## How it works

```
Magic Trackpad 2 (BT) ── BTHENUM devnode ── hidbth / hidclass ── HID collections
                                                              ├─ Col02  vendor (battery, ignored)
                                                              └─ Col01  mouse collection (mouhid)
                                                                    ▲  LowerFilter: mactouchpump2.sys
mactouchpump2.sys (kernel filter, windows/driver/)
  · detours the HID transport dispatch, sends the mode-switch feature report F1 02 01
    (the pad then sends raw 0x31 multitouch frames only — the mouse collection goes silent)
  · reads those frames itself with IOCTL_HID_READ_REPORT and queues them for user mode
  · control device \Device\mactouchpump2:  IOCTL_MACTOUCH_GET_STATE (diag),
                                           IOCTL_MACTOUCH_READ_FRAME (blocking, gives the next frame)
mactouch.exe (user-mode engine, windows/mactouch.cpp)
  · opens \??\mactouchpump2, decodes each 0x31 report (ms -> mm, touches with state 0x80)
  · Recognizer (windows/mactouch_recognizer.* — C++17 port of analysis/recognizer.py, model v3)
  · SendInput: relative moves / L,R buttons / WHEEL,HWHEEL
  · neutralises Windows pointer acceleration while running, restores it on exit
```

Notable behaviours of the recognizer/engine (details in `MAPPING.md` §3 and `windows/README.md`):

- pointer: the **topmost** touching finger moves the cursor (`dx = +g(v)·Δx_mm`, `dy = −g(v)·Δy_mm`),
  gain table fitted on macOS, `g(v)` interpolated log-log in finger speed; a finger landing
  above the driver takes over anchored (no jump); a finger below is ignored for the pointer.
- **resolution-scaled gain**: the table was fitted on a 2048x1152 display; the engine scales
  emitted deltas by `screen / 2048x1152` per axis (as physical pixels). On 1920x1080 the factor
  is 0.9375. `--gain <x>` multiplies on top.
- scroll: when two fingers move concurrently (each EMA speed > 5 mm/s and > 0.5 mm from its
  landing, no button held) the pointer freezes and WHEEL/HWHEEL come from the scroll-centroid
  speed (`px/mm = 1.228·v^0.378`, floor 4 px/mm; natural direction: fingers up → wheel
  forward-negative); momentum after the fingers lift (λ = 3.90 1/s, ≥ 80 mm/s start, 60 Hz).
  Three or more fingers: nothing.
- clicks: from bit 0 of byte 1 of the 0x31 report (the physical button). One finger = left,
  ≥ 2 fingers = right; **staggered two-finger click**: a press with one finger that landed
  within `right_click_delay_ms` (200 ms, in `windows/mactouch_config.h` and
  `analysis/recognizer.py` DEFAULTS) is held back — the second finger landing in time makes
  it a right click, otherwise it resolves to a left click. Click + move = drag / right drag.
- mouse settings while running: `SPI_SETMOUSE` thresholds 0/0 accel 0, speed 10 (1:1 pointer)
  saved to `%LOCALAPPDATA%\mactouch\state.txt` and restored on exit / `mactouch.exe stop`.

## Requirements

- Windows 10 x64, a Bluetooth Magic Trackpad 2 paired with Windows (inbox `hidbth` stack —
  Boot Camp's Apple trackpad driver gets removed by the installer).
- Legacy BIOS boot / **Secure Boot off** (the filter is self-signed; kernel test signing is
  used). On this Mac (iMac, Boot Camp) Secure Boot was never enabled.
- Administrator PowerShell.
- For building from source (all binaries are git-ignored, so first install builds them):
  MSVC Build Tools 2022 + Windows SDK 10.0.26100 + WDK 10.0.26100. Installed on this machine with:
  `winget install Microsoft.VisualStudio.2022.BuildTools --override "--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"`
  and `winget install Microsoft.WindowsWDK.10.0.26100`.

## Installation (one shot)

From an **elevated** PowerShell in the repository folder (the script elevates itself if it
is not elevated):

```powershell
powershell -ExecutionPolicy Bypass -File windows\setup.ps1
```

`windows\setup.ps1` logs to `windows\setup.log` and is idempotent — run it any time to
repair. It:

1. turns on kernel test signing (`bcdedit /set testsigning on`) if it is off;
2. creates the self-signed code-signing certificate `CN=mactouch test signing` (10 years) and
   trusts it in `LocalMachine\Root` and `LocalMachine\TrustedPublisher`;
3. removes Boot Camp's Apple trackpad driver (`appletpp*.inf`, "Apple Multi-Touch Pro") — it
   hides the vendor interface and owns the mouse collection;
4. builds if needed (`driver\build.bat`, `build_mactouch.bat`, `build_recognizer_test.bat`,
   `build_mactouch_verify.bat`), then signs the filter (`Inf2Cat` + `signtool`);
5. installs the filter INF (`pnputil /add-driver driver\mactouchpump.inf /install`) and makes
   sure the trackpad's HID mouse-collection devnode (`HID\...&0265&Col01`) is bound to it
   (`pnputil /restart-device` / disable-enable if needed);
6. registers the logon task **`mactouch`**: at every logon it starts `mactouch.exe run`
   hidden for the current user with **highest privileges** (log: `windows\mactouch.log`).
   Elevation is needed: Windows UIPI blocks `SendInput` from a medium-integrity process
   while an elevated window is in the foreground (Task Manager, regedit, an admin console) —
   the cursor would freeze until you alt-tab away;

If test signing had to be switched on (or a reboot is needed to finish the binding), the
script tells you to reboot and registers a one-shot SYSTEM task `mactouch-setup-once` that
reruns `setup.ps1 -Auto` after the next boot to finish steps 5-6, then removes itself. On a
fresh Boot Camp machine that means: run setup → reboot → after boot/logon the layer is active
(no second manual run needed). Then verify:

```powershell
Get-ScheduledTask mactouch | Format-List TaskName,State      # logon task registered
Get-PnpDevice -Class Mouse | Where-Object InstanceId -match '0265'   # "Magic Trackpad 2 touch collector (mactouch pump)"  Status OK
windows\mactouch_verify.exe                                   # fullscreen dot-vs-cursor test, esc quits
```

Manual equivalent of the script (for reference / debugging), all elevated:

```powershell
bcdedit /set testsigning on                                     ;# then reboot (Secure Boot off)
# certificate + trust: see step 2 of setup.ps1 (New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=mactouch test signing")
pnputil /enum-drivers                                           ;# find Apple Multi-Touch Pro appletpp*.inf …
pnputil /delete-driver oemNN.inf /uninstall /force              ;# … and remove it
cd windows\driver; build.bat; inf2cat /driver:. /os:10_X64; signtool sign /sm /s My /sha1 <thumbprint> /fd sha256 mactouchpump2.sys; signtool sign … mactouchpump2.cat
pnputil /add-driver mactouchpump.inf /install
pnputil /restart-device "HID\{00001124-0000-1000-8000-00805f9b34fb}_VID&0001004c_PID&0265&Col01\8&30c4fcab&0&0000"
```

## Using the translation layer

At logon the engine starts by itself (task `mactouch`, hidden, log `windows\mactouch.log`).
From a terminal in `windows\`:

```
mactouch.exe run [--no-epp] [--gain <x>] [--log <file>]   # run in the foreground (Ctrl-C or `mactouch.exe stop` stops it; mouse settings restored)
mactouch.exe stop                                         # stop a running engine (also works when started from the logon task) and restore mouse settings
mactouch.exe replay <frames.tsv> [--speed x] [--dry] [--log f]   # drive the emitter from a recording, no device needed
mactouch.exe selftest <frames.tsv> <expected.csv>         # run mactouch_recognizer_test.exe (port check)
mactouch_recognizer_test.exe selftest replay\synth-vectors.frames.tsv replay\synth-vectors.expected.csv   # etc. (4 replay pairs)
```

Gestures: one finger moves the cursor; two fingers move = scroll (pointer freezes), flick =
momentum; physical click with one finger = left (click-drag works); physical click with two
fingers (fingers may land up to 0.2 s apart) = right click / right drag; three fingers =
ignored; taps do nothing (tap-to-click is off).

## Verify tool (dot vs real cursor)

`windows\mactouch_verify.exe` (build: `build_mactouch_verify.bat`) is the Windows counterpart
of the macOS `verify/mactouch-verify`: fullscreen black canvas drawing the recognizer's
predicted dot (white = released, yellow = left held, red = right held) from the touch frames,
next to the real OS cursor (move it with a mouse to compare). HUD: err now, last resync error
+ resync count, gain scale + resolution factors, buttons, target / hits / misses, device
status, frame count and dt. Keys: `space` resync dot to the cursor, `c` hide/show cursor,
`q` spawn a random target (click with the dot inside = hit), `[`/`]` gain scale ×0.9/×1.1,
`esc` quit.

## Capturing and replaying (offline tooling)

```
python windows\pump_reader.py --seconds 60 --out windows\captureN.jsonl      # raw frames: t, t_ns, wall_ns, raw hex, decoded touches
python windows\pump_reader.py --diag                                         # filter counters (MACTOUCH_DIAG)
python windows\capture_to_session.py windows\captureN.jsonl -o windows\sessionN.jsonl --id winA   # -> macOS session jsonl shape
python analysis\export_replay.py windows\sessionN.jsonl --out-dir windows\replay                  # -> frames.tsv + expected.csv
python analysis\test_recognizer.py                                            # Python reference unit tests (14 vectors + 33 extra cases)
```

`windows\replay\` holds four replay pairs used by `mactouch_recognizer_test.exe selftest`:
`synth-vectors` (2009 frames / 14 scenarios), `guided-20261217-164451` (5886 / 14),
`guided-ambiguous-20261218-150756` (7660 / 15) and `windows-20261219` (665 / 1, first real
Windows capture). All four must report `mismatches: 0, missing: 0 -> OK`.

## Uninstall / rollback

```powershell
# elevated:
windows\mactouch.exe stop
Unregister-ScheduledTask -TaskName mactouch -Confirm:$false
Get-ChildItem C:\Windows\System32\DriverStore\FileRepository -Directory | Where-Object Name -like 'mactouchpump.inf*' | ForEach-Object { pnputil /delete-driver (Get-ChildItem $_.FullName -Filter *.inf).Name /uninstall /force }
#   (or: pnputil /enum-drivers → delete the oemNN.inf whose Original Name is mactouchpump.inf)
bcdedit /set testsigning off          ;# reboot
# remove the cert (optional): Get-ChildItem Cert:\LocalMachine\My,Cert:\LocalMachine\Root,Cert:\LocalMachine\TrustedPublisher | Where-Object Subject -eq 'CN=mactouch test signing' | Remove-Item
# reinstall Apple's trackpad driver by rerunning the Boot Camp driver installer if wanted
```

## Troubleshooting

- **Trackpad shows a driver error / nothing works after install**: the filter devnode is
  `HID\...&0265&Col01`. Check `Get-PnpDevice -Class Mouse | ? InstanceId -match '0265'` →
  should be "Magic Trackpad 2 touch collector (mactouch pump)" `Status OK`; if not, rerun
  `windows\setup.ps1` (it restarts/disables-enables the devnode, bumps nothing else) and if
  PnP says "pending reboot", reboot. Diag: `python windows\pump_reader.py --diag` (needs the
  filter loaded) or `HKLM\SYSTEM\CurrentControlSet\Services\mactouchpump2\D..`.
- **Test signing is off**: watermark missing / `bcdedit /enum {current}` shows
  `testsigning No` → `setup.ps1` step 1 + reboot. Secure Boot must be off.
- **`mactouch.exe run` says it cannot open `\\.\mactouchpump2`**: the filter isn't loaded (see
  above) or the trackpad isn't connected. The engine waits 60 s at startup for the device.
- **Cursor moves but feels too fast/slow**: gain is scaled by resolution
  (2048x1152 reference) — use `--gain 0.95` etc.; for live experiments use
  `mactouch_verify.exe` (`[` `]`).
- **Clicks feel delayed / right-click misfires**: `right_click_delay_ms` (200 ms) in
  `windows\mactouch_config.h` and `analysis/recognizer.py` DEFAULTS — rebuild + redeploy the
  engine after changing (and keep the Python reference + replay CSVs consistent).
- **Mouse feels different while the engine runs**: intentional — Windows pointer acceleration
  is disabled (thresholds 0/0, speed 10) while `mactouch.exe run` is active and restored when
  it stops (`mactouch.exe stop` restores even after a crash via the saved state file).
- **Cursor freezes while Task Manager (or another elevated window) is in front**: the engine
  was started without elevation — UIPI blocks synthetic input into higher-integrity windows.
  Rerun `windows\setup.ps1` (the logon task must use `RunLevel Highest`), then restart the
  engine (`mactouch.exe stop`, start the task or log on again).
- **Two cursors / pad moves the real cursor by itself**: the pad is not in multitouch mode
  (mode-switch feature report F1 02 01 not accepted yet — the filter retries every 2 s; check
  `--diag` ModeSwitched). 

## Layout (Windows side)

```
windows/
  setup.ps1                 one-shot installer (test signing, cert, bootcamp driver removal, build, sign, install, logon task)
  mactouch.cpp              live engine (mactouch.exe): reader -> recognizer -> SendInput; run / replay / selftest / stop
  mactouch_verify.cpp       verify canvas (mactouch_verify.exe)
  mactouch_config.h         recognizer constants (DEFAULTS of analysis/recognizer.py)
  mactouch_recognizer.h/.cpp  C++17 port of the recognizer (platform-free)
  mactouch_recognizer_test.cpp  replay selftest harness
  build_mactouch.bat, build_mactouch_verify.bat, build_recognizer_test.bat
  pump_reader.py            user-mode frame reader / diag / capture (writes raw jsonl)
  capture_to_session.py     capture jsonl -> macOS session jsonl shape
  replay/                   replay frames.tsv + expected.csv (4 pairs)
  mactouch_probe.cpp        HID probe / descriptor dump / decoder conformance (step-2 starter kit)
  vectors.txt               2009 decoder conformance vectors
  findings.md, README.md    measured findings and notes from the Windows work
  driver/                   kernel filter: mactouchpump.c/.inf, build.bat, README.md
data/, analysis/, capture/, verify/   step-1 macOS capture tooling and the reference model (below)
TODO.md, RESEARCH.md, MAPPING.md      the Windows playbook, the architecture research, the protocol/model spec
```

---

# Step 1 — macOS capture tooling, analysis and model spec (reference)

A translation layer for Windows (Boot Camp, Tiny10) that recreates the macOS trackpad *feel*
on a Magic Trackpad 2, including two-finger right-click-and-drag. This repository is **step 1**:
the capture tooling and ground-truth analysis on macOS, the report → gesture → Windows-output
spec, and the Windows architecture research.

Read in this order:

1. **`RESEARCH.md`** — what Windows sees of the Magic Trackpad 2, prior art (imbushuo /
   vitoplantamura / Magic Utilities / Boot Camp), three architectures, recommendation
   (Stage 0 signed PTP driver as baseline → Stage 1 user-mode macOS-feel engine → Stage 2 kernel
   filter if suppression/latency demands it), latency budget, step-2 experiment checklist.
2. **`MAPPING.md`** — the `0x31` report layout with bit tables, decode pseudocode, a worked
   hex example, coordinate calibration, this Mac's preference ground truth, the macOS-shaped
   recognizer state machine, the gesture → `SendInput` table, and the list of constants that
   the guided capture is meant to fit.
3. **`data/synth/VALIDATION.txt`** — the conformance test result (14 scenarios, 2009 frames).

**Design decision (2026-12-17): Tap to click is OFF and tap gestures are out of scope.** The
user does not want tap-to-click on this trackpad. The guided session was run in that exact
configuration and confirmed macOS does *nothing* for 1-finger taps, 2-finger taps and
tap-hold-drags; a two-finger hold-and-drag without a press **scrolls**; the right-click-and-drag
gesture is the **two-finger physical click + drag**. The recognizer therefore defaults to
`tap_to_click=False` (the tap-enabled branch remains behind `tap_to_click=True`, untested
against real macOS). In the guided session the four tap steps (`tap1`, `tap2`, `drag1_tap`,
`drag2_right`) are expected to produce no clicks — skip them or ignore their output.
All numbers in `MAPPING.md` §3.3 are fitted from that session.

## Layout

```
capture/
  capture.swift         mactouch-capture: HID reports + MultitouchSupport frames + CGEventTap ground truth + marks/notes + --guide
  virtual_tp2.swift     virtual-tp2: encodes the 0x31 report format and emits scripted gesture vectors (offline; --live needs a virtual-HID entitlement this macOS denies)
  post_events.swift     post-events: posts synthetic CGEvents (used to validate the ev path)
  probes/               one-off probes (HID interfaces/permissions, MultitouchSupport, event tap, cross-process event posting)
  mactouch-capture, virtual-tp2, post-events   built binaries (swiftc -O, x86_64)
analysis/
  export_vectors.py     writes windows/vectors.txt from data/synth/
  tp2.py                decoder for report 0x31 / 0x02 / 0xF7 → frames (pure stdlib)
  validate_synth.py     encoder→hex→decoder round-trip vs LABELS (conformance)
  analyze_capture.py    summarize a capture: HID iface/rid counts, touch episodes + heuristic labels, ev scroll/click timeline
  analyze_ambiguous.py  slice a --guide-ambiguous capture by step: per phase (finger set changes) the finger
                        displacements (* = topmost), the real cursor displacement (ev), the recognizer's output
  check_ambiguous_model.py  validate the pointer/scroll model on a capture: candidate-driver comparison
                        (topmost vs oldest/newest/leftmost/rightmost/lowest) + recognizer-vs-cursor error
  recognizer.py         reference implementation of the recognizer state machine (MAPPING §3): decoded frames → abstract ops
                        (move/ldown/lup/rdown/rup/vscroll/hscroll), with all TO-FIT constants in one CFG dict
  test_recognizer.py    runs recognizer.py over the scripted vectors and asserts the expected op stream per scenario
  test_cpp_decoder.py   host-compiles the decoder part of windows/mactouch_probe.cpp and runs it on windows/vectors.txt
  make_pseudo_captures.py  wrap the vectors as capture-shaped JSONL for analyze_capture.py
run_tests.sh            validate_synth + test_recognizer + test_cpp_decoder + py_compile (all checks that need no hands/Windows)
verify/
  mactouch_verify.swift   fullscreen black canvas: white dot = recogniser-predicted cursor from the trackpad
                          contact stream; space resync · c toggle real cursor · q random target · [ ] gain scale
  mactouch-verify         built binary; selftest_frames.txt + make_selftest_frames.py for the port check
  README.md               usage + how to tune
TODO.md                 Windows playbook: toolchain on a clean Tiny10, device recon, suppression test,
                        recognizer port + offline replay test, live engine plan, verification list
windows/
  replay/                 frames.tsv + expected.csv exports for the offline recognizer replay test
  mactouch_probe.cpp    step-2 starter: HID collection probe + report-descriptor dump + decoder conformance + overlapped read loop + SendInput smoke test (decoder host-tested; Win32 wrapper not yet compiled on Windows)
  vectors.txt           2009 decoder conformance vectors exported from data/synth/ (analysis/export_vectors.py)
  README.md             build/run order on the Tiny10 machine (RESEARCH §5 checklist items 1-5)
data/
  synth/                14 scenarios: LABELS-<sc>.json + reports-<sc>.jsonl + VALIDATION.txt + RECOGNIZER_TEST.txt + pseudo-capture-*.jsonl
  macos-prefs.txt       defaults dump quoted in MAPPING §2
  test_*.jsonl          plumbing tests (event tap, guide mode, fabricated mt+ev for the fit)
  sessions/             guided sessions (written by run_guided.sh)
run_guided.sh           guided session on the Mac: capture → analyze → fit
run_guided_ambiguous.sh guided session for the ambiguous finger-ownership cases (--guide-ambiguous):
                        capture → analyze_ambiguous.py (per-phase: fingers, real cursor, recognizer)
```

## Quick start (macOS)

```bash
# rebuild if needed
swiftc -O capture/capture.swift -o capture/mactouch-capture
swiftc -O capture/virtual_tp2.swift -o capture/virtual-tp2
swiftc -O capture/post_events.swift -o capture/post-events

# conformance vectors + decoder check
for sc in idle move1 tap1 click1 click1_drag tap2 click2 right_drag_tap right_drag_click \
          left_drag_tap scroll2_slow scroll2_flick scroll2_horiz edge_codes; do
  ./capture/virtual-tp2 --scenario $sc --out data/synth
done
python3 analysis/validate_synth.py          # expect: 14 scenarios, 2009 frames, ALL OK
./run_tests.sh                              # + recognizer tests + C++ decoder test + py_compile

# decode any capture / vector file
python3 analysis/tp2.py data/synth/reports-right_drag_tap.jsonl --limit 20

# smoke test of the capture tool (idle, 5 s, all sources)
./capture/mactouch-capture --out data/test_idle.jsonl --duration 5 --label idle

# ★ the real thing: guided gesture session (the bit that needs hands on the pad)
./run_guided.sh
```

### Guided session (what it is)

`run_guided.sh` starts `mactouch-capture --guide`, which prints 16 step instructions (idle,
1-finger slow/fast move, tap, click, click-drag, 1-finger tap-style drag, 2-finger tap, 2-finger click,
**2-finger right-drag tap-style**, **2-finger right-drag click-style**, slow scroll, flick,
horizontal scroll, 1-finger scroll control). For each step: perform the gesture, press Enter.
With Tap to click off (the target configuration) the tap steps produce no events by design.
The session writes one JSONL with

- `hid` — raw HID input reports of every interface of the trackpad + keyboard (keys become `mark`s)
- `mt` — MultitouchSupport contact frames (per-finger mm positions, size, pressure, angle, state; the decoded finger ground truth macOS itself uses)
- `ev` — CGEventTap ground truth: left/right mouse down/up/drag, **scroll events with `fixAxis1` precise deltas, scrollPhase (1 began / 2 changed / 4 ended) and momentumPhase (1 began / 2 cont / 4 ended)**
- `note` — step boundaries (`step_done` with the step id)

then runs `analyze_capture.py` and `fit_macos_gains.py` over it; the fit output (tables of
px/mm vs finger speed, pt/mm vs speed, momentum λ, click alignment) is what goes into
`MAPPING.md` §3.3.

**Before running it:** in System Settings → Trackpad, enable **Tap to click** and check
**Secondary click = Click with two fingers**, so the tap-based right-drag variants are
actually produced by macOS (this Mac's stored prefs currently have `Clicking = 0`,
`TrackpadRightClick = 1`, `TrackpadMomentumScroll = 1` — see `data/macos-prefs.txt`).

## What is verified (state after the 2026-12-17 guided session)

Verified on this machine (macOS 15.8.3, iMac Intel):

- `mactouch-capture` runs; it enumerates and opens all 5 HID interfaces of the Magic Trackpad 2
  + the Magic Keyboard, opens the MultitouchSupport device (family 0x81, 30×22 sensor), starts
  the CGEventTap. `--guide` ran a complete 16-step session
  (`data/sessions/guided-20261217-164451.jsonl`: 301 s, 5,886 `mt` frames at 89 Hz, 9,804 `ev`
  events, 35 key marks, 17 notes).
- **The macOS control law is fitted** (`analysis/fit_macos_gains.py` →
  `data/sessions/last-fit.md`; folded into `MAPPING.md` §3.3): pointer gain table + power law
  g(v) = 1.033·v^0.495 (sign: dx = +g·Δx, dy = −g·Δy — MT y is up-positive); scroll gain |g_s(v)| = 1.228·v^0.378 px/mm; scroll sign (natural:
  finger up → negative WHEEL; finger right → negative HWHEEL); momentum λ = 4.30 1/s fitted
  (model 3.90), initial 1.12 × last delta, 18 ms gap, 1.2–1.3 s, 2690–3288 px; thresholds
  S_tap 0.85 mm, S_scroll 1.0 mm; click timings; `ptAxis` = 10.06 × lines at 60 Hz.
- **Behavioural findings**: two-finger physical click → right click (4×); two-finger physical
  click + drag → right drag (2×, the "right click and drag" gesture); with Tap to click off,
  tap / two-finger tap / tap-hold-drag produce nothing and two-finger hold-drag scrolls;
  pointer frozen during scroll; physical `ldown`/`rdown` 55–338 ms after finger contact (press
  latency), release 11–45 ms before the finger leaves. The accidental 1-finger left drag at the
  start of step 10 (`click2_drag_right`) is identified and excluded from the right-drag numbers.
- **The ambiguous session (2026-12-18)** `data/sessions/guided-ambiguous-20261218-150756.jsonl`
  (16 steps, 7,661 mt frames, 8,481 ev events) settled the pointer-ownership questions and
  changed the model (`MAPPING.md` §3.1, §3.1.2): the pointer is driven by the **topmost** finger
  (largest MT y), not the newest/oldest; a new finger landing above the driver takes it anchored
  (no jump), below it is ignored; driver switches always re-anchor. Scroll engages when **two
  fingers move concurrently** (EMA speed > 5 mm/s and > 0.5 mm from landing each, no landing-time
  window — a second finger landing 2.4 s later still scrolls), never during a held click; a 3rd
  finger landing mid-scroll does not change the scroll centroid; after a scroll ends by lifting
  a finger the pointer resumes anchored and immediately. `analysis/check_ambiguous_model.py`:
  topmost mean |err| 4.0 px vs 7.2 (newest) / 19.9 (oldest) on 81 distinguishable bins; whole-file
  recognizer error 4.5 px mean (median 2.5, p90 9.3) per 100 ms bin.
- The reference recognizer (`analysis/recognizer.py`) with the fitted constants passes
  `analysis/test_recognizer.py`: 14 scripted vectors in the target configuration + 4 tap-on
  variants + 27 hand-built edge cases (topmost-driver, scroll-gate, drag and click edge cases)
  — all OK (`data/synth/RECOGNIZER_TEST.txt`). The Swift port in `verify/` matches it on every
  vector and on the topmost scenarios (`verify/mactouch-verify --selftest`).
- The decoder + generator round-trip on 14 scenarios / 2009 frames with 0 mismatches; the C++
  decoder in `windows/mactouch_probe.cpp` passes the same 2009 vectors (host shim), a `0xF7`
  double report and a boundary vector.

Not verified / blocked:

- Raw `0x31` bytes from the real device — macOS never exposes them (Apple's driver consumes
  them), so `hid` record count is 0 and the remaining **TO VERIFY** items in `MAPPING.md` §1.1
  (click-byte bits above bit 0, real touch-state values, tracking-id reuse) wait for Windows.
- The tap-on recognizer branch (`tap_to_click=True`) was never exercised against real macOS
  because tap gestures are not wanted in this configuration.
- Live emission from `virtual-tp2 --live` (needs a virtual-HID entitlement this macOS denies);
  vectors are generated offline.
- Anything on Windows: the step-2 checklist is `RESEARCH.md` §5, starter code in `windows/`.

## Files not to lose

- `data/synth/LABELS-*.json` + `reports-*.jsonl` — hand this pair to the Windows implementation
  as its decoder unit-test corpus (the validator is 40 lines of logic).
- `data/test_post4.jsonl` — the event-tap reference for what `scroll`/`ldown`/`ldrag` records
  look like (and the phase/momentum encodings).
- `data/macos-prefs.txt` — the settings snapshot referred to by MAPPING §2.
- `data/sessions/guided-20261217-164451.jsonl` + `last-fit.md` + `last-analysis.txt` — the
  first guided session and its fit (the source of every number in MAPPING §3.3).
