# TODO — Windows side (Stage 1: the user-mode translation layer, Tiny10)

You are on the Boot Camp Windows 10 (Tiny10) partition of the iMac, machine freshly set up, no
development tools. This file is the whole playbook: what to install, in what order to probe the
device, how to validate the ported recognizer offline (no pad needed), then how to build and
test the live engine (the app that turns trackpad reports into macOS-feeling cursor/scroll/button
input).

**Read first** (on the Mac or from `C:\mactouch`):

- `RESEARCH.md` — §0 bottom line (Route B decision, 2026-12-18), §4 (how Route B works: reading
  the vendor collection, suppression, `SendInput` pitfalls, latency), §5 (the experiment
  checklist E1–E8 that this file turns into steps).
- `MAPPING.md` — §1 (the `0x31` report layout), §3.1 (the recognizer model v3: topmost-finger
  driver, scroll gate), §3.3 (the fitted constants), §3.4 (scroll→wheel units).
- `windows/README.md` — what `mactouch_probe.cpp` already does.

The reference implementation of the recognizer is `analysis/recognizer.py` (v3, tested);
`verify/mactouch_verify.swift` contains a second, line-by-line port (Swift). The Windows C++ port
is checked against the Python reference by the replay files in `windows/replay/`.

---

## 0. Definition of done (Stage 1)

A single native executable `mactouch.exe` (no installer, no driver, no signing):

1. opens the trackpad's **vendor HID collection** (report `0x31`, multitouch mode via feature
   report `F1 02 01`) over Bluetooth and decodes every frame;
2. runs the **ported recognizer** (MAPPING §3.1, constants §3.3) — and passes the offline replay
   tests bit-for-bit against the Python reference (`windows/replay/`);
3. emits pointer moves, left/right button edges, wheel/hwheel and momentum through `SendInput`,
   with Windows' own pointer acceleration neutralised while it runs;
4. keeps the **inbox mouse collection** from also driving the cursor (the double-input problem,
   §3 below);
5. starts and stops cleanly: restores mouse settings, re-enables the mouse collection if it
   disabled it, survives trackpad disconnect/reconnect.

Not in scope for Stage 1: a driver, signing, test-signing mode, an installer, a GUI, the tap
gestures (`tap_to_click` stays `False`), three-finger gestures.

---

## 1. Toolchain on a clean Tiny10

Nothing beyond the probe is strictly required to start. Everything else is optional.

| what | why | how |
|---|---|---|
| **MSVC Build Tools 2022** | compile the probe, the recognizer test, the engine | "Build Tools for Visual Studio 2022" from <https://visualstudio.microsoft.com/visual-cpp-build-tools/> → tick **Desktop development with C++** (MSVC v143 + Windows 10/11 SDK). ~2 GB, no IDE. |
| *(alternative)* winget | unattended install if winget survived Tiny10 | `winget --version` first. If present: `winget install Microsoft.VisualStudio.2022.BuildTools --override "--quiet --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"` |
| Python 3.x *(optional)* | re-run `analysis/*.py` on Windows; not needed for the replay test | <https://www.python.org/downloads/windows/> — tick "Add to PATH". All replay data is already exported as plain text, so you can skip it. |
| Git *(optional)* | versioning on the PC | <https://git-scm.com/download/win> — or just copy the folder over. |
| Wireshark (already installed) | not needed for Stage 1; keep it for a BT-level sanity check if the vendor collection misbehaves | — |

**Open the right shell.** After installing Build Tools: Start → "**x64 Native Tools Command
Prompt for VS 2022**" (or from any cmd: `call "C:\Program Files (x86)\Microsoft Visual
Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat"`). Check: `cl` prints the compiler banner.

**Copy the repo** to `C:\mactouch` (from macOS the Boot Camp NTFS volume is mounted read-only at
`/Volumes/...`; or use a USB stick). Everything needed is in the folder: `windows/` (probe,
replay data), `analysis/` (reference), `data/` (~12 MB), `RESEARCH.md`, `MAPPING.md`.

> Do **not** install `vitoplantamura/MagicTrackpad2ForWindows`, the Boot Camp Apple driver, or
> Magic Utilities on this machine while developing Stage 1 — they take the device over and
> change what Windows exposes. Install one of them only temporarily for E8 (reference behaviour)
> and uninstall before continuing.

---

## 2. Build the probe and look at the device (read-only, no risk)

From `C:\mactouch\windows`:

```bat
cl /O2 /EHsc mactouch_probe.cpp /link setupapi.lib hid.lib user32.lib

mactouch_probe.exe decode vectors.txt
::   expect:  vectors: 2009  mismatches: 0        <- decoder compiled and agrees with the Mac corpus

mactouch_probe.exe probe           > probe-output.txt
mactouch_probe.exe desc --vid 04C --pid 0265   > descriptor.txt
```

Record in `windows/findings.md` (create it; this is the file you bring back to the Mac):

- [ ] **E1a — collections.** `probe` lists every HID top-level collection with VID/PID,
      usage page/usage, input/feature report lengths, product name, hardware id, interface path.
      Expect a HID-compliant mouse (`page 0001 usage 0002`), the vendor collection
      (`page FF00 usage 000B`) and possibly more vendor collections (`FF00/0003`, `FF00/000C`,
      `FF00/000D`, `FF00/0011` were the five interfaces on the Mac; names/numbers may differ).
      Note each `page/usage`, `in=` length, `feat=` length, and which device has `ColNN` in its
      hardware id.
- [ ] **E1b — which collection carries report `0x31`.** Search `descriptor.txt` for a report id
      `0x31` (descriptor bytes `85 31`). Record that collection's `in=` length
      (`InputReportByteLength`) — that is the buffer size for `ReadFile`.
- [ ] **E1c — mode-switch feature report.** Is there a feature report id `0xF1` in the vendor
      collection's descriptor (the multitouch-mode switch `F1 02 01`)? Record yes/no.
- [ ] **E1d — the `TO VERIFY` items of MAPPING §1.1** (macOS never exposed raw bytes): click-byte
      bits above bit 0 (do they change on a hard press?), the real touch-state values, whether
      touch ids are reused. Look at the hex output while two fingers are down and during a
      physical click (`mactouch_probe.exe read ...` prints the raw hex too).

### 2.1 Raw touch stream (E2)

Touch the pad one finger and run (with **no** trackpad driver installed — inbox only):

```bat
mactouch_probe.exe read --vid 004C --pid 0265 --page FF00 --usage 0B --seconds 10
mactouch_probe.exe read --vid 004C --pid 0265 --page FF00 --usage 0B --mode-switch --seconds 20
```

- [ ] without `--mode-switch`: note what arrives (expected: no `0x31` touch frames, the pad
      may be in mouse mode);
- [ ] with `--mode-switch`: decoded frames should appear for a one-finger slide —
      `t, clicks, click, n, id, x, y ...`, matching `analysis/tp2.py` on the same gesture.
      Copy 5–10 lines into `findings.md`;
- [ ] note whether touching the pad **moves the cursor** (it will: inbox mouse collection active)
      → that is the double-input problem, to be solved in §3;
- [ ] after a successful `--mode-switch`, stop the probe (the handle closes), start it again
      **without** `--mode-switch` and touch the pad: do touch frames still arrive (does the mode
      stick while the device stays paired/powered)? Also check after a BT power cycle / re-pair.
      Record the answer — the engine needs to know when to re-send `F1 02 01`.

### 2.2 Injection sanity check (E5)

```bat
powershell -Command "Get-ItemProperty 'HKCU:\Control Panel\Mouse' | Select MouseThreshold1,MouseThreshold2,MouseSensitivity,MouseSpeed"
mactouch_probe.exe inject 30
```

- [ ] the cursor must move by the injected counts. Record the four registry values (these are
      Windows' pointer acceleration: thresholds 0/0 + speed 10 = 1:1). Note whether "Enhance
      pointer precision" is ticked in Settings → Mouse → Additional mouse options → Pointer
      Options.
- [ ] **1:1 check**: with EPP off / thresholds 0 / speed 10, does `inject 100` move exactly
      100 units (px at 100 % DPI)? Note the monitor DPI scaling (Settings → Display → Scale)
      and whether multi-monitor is involved. The engine must set thresholds 0 and speed 10
      while it runs and restore the saved values on exit (MAPPING §3.3 + RESEARCH §4.3).

---

## 3. Suppression test — the make-or-break experiment (E3, RESEARCH §4.2 option 1)

The inbox "HID-compliant mouse" collection drives the cursor from the same device. Our layer
also injects cursor motion → without suppression the cursor moves twice as far. The chosen
Stage-1 method: **disable the mouse top-level-collection devnode** (admin, no driver).

In an **admin** PowerShell:

```powershell
Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like '*VID_004C*PID_0265*' } |
    Format-Table -AutoSize Status, Class, FriendlyName, InstanceId
```

You will see several instances (one per HID collection, `...&Col01`, `&Col02`, …). The mouse
collection is the one whose class is Mouse / HIDClass and whose `ColNN` matches the
`page 0001 usage 0002` collection printed by `probe` (cross-check the number against the
`hwid=` line of `probe-output.txt`).

```powershell
Disable-PnpDevice -InstanceId '<that InstanceId>' -Confirm:$false      # to undo: Enable-PnpDevice -InstanceId '<...>'
```

Then, with the probe reading the vendor collection (`read ... --mode-switch --seconds 60`):

- [ ] touch the pad: the **cursor must not move**, and the decoded touch frames must **keep
      arriving** (the vendor collection is a separate devnode and is unaffected);
- [ ] leave the probe reading for ≥ 5 minutes idle and touch again: frames must still arrive
      (the open handle on the vendor collection should keep the device out of selective
      suspend — confirm it);
- [ ] power-cycle the trackpad (or `Disable/Enable` Bluetooth): does the mouse collection come
      back enabled (i.e. does the suppression have to be re-applied on every reconnect)? Does
      the vendor collection path change? Record both.
- [ ] `Enable-PnpDevice` afterwards: cursor motion from the pad returns.

Write the result in `findings.md` (`E3: pass/fail`, what had to be re-applied after reconnect).

**If option 1 fails or is flaky** (cursor still moves, devnode returns on every BT event,
other devices get confused): do **not** panic and do **not** start a driver immediately —
first record exactly what happens. The Stage-2 fallback is a minimal KMDF HID upper filter
(RESEARCH §4.2 option 2, §4.5: test-signing is allowed — `bcdedit /set testsigning on`, Secure
Boot off, see E7) that drops the mouse collection's input reports; the engine itself stays
user-mode.

---

## 4. Port the recognizer to C++ and validate it offline (no device, no admin)

This is the main coding task and it can be done on any machine. Reference:
`analysis/recognizer.py` (v3). Expected result is **identical op streams**: the test data in
`windows/replay/` was exported from the Python reference.

### 4.1 Files to create

| file | content |
|---|---|
| `windows/mactouch_recognizer.h` / `.cpp` | platform-free port of `Recognizer` (no Windows headers). Types: `struct Touch { int id; double x_mm, y_mm; }; struct Frame { uint64_t t_ns; bool click; std::vector<Touch> touches; }; struct Op { enum Kind { Move, LDown, LUp, RDown, RUp, VScroll, HScroll } kind; int dx = 0, dy = 0, d = 0; double t_ms = 0; };` class `Recognizer { public: explicit Recognizer(const Config& cfg = Config()); std::vector<Op> feed(const Frame& f); void tick(uint64_t t_ns); ... }` plus `std::vector<Op> run_frames(const std::vector<Frame>&, const Config&, double tick_ms = 16.7)` mirroring `analysis/recognizer.py::run_frames`. Use **double** everywhere (Python floats are doubles). |
| `windows/mactouch_config.h` | the `DEFAULTS` table (below), one struct, comments copied from `recognizer.py` |
| `windows/mactouch_recognizer_test.cpp` | `selftest <frames.tsv> <expected.csv>` — see 4.3 |

### 4.2 Constants (exact values, from MAPPING §3.3 / `recognizer.py` DEFAULTS)

```
tap_to_click = false            (tap paths not needed; keep the flag if you want, port them last)
two_finger_tap_right_click = true, click_two_fingers_right = true
s_tap_mm = 0.85                 pointer deadband (driver displacement from its anchor)
s_slop2_mm = 1.2, s_scroll_mm = 1.0, t_hold_ms = 350, t_hold2_ms = 180, t_join_ms = 150   (tap-class only)
v_scroll_mm_s = 5.0             scroll gate: per-finger EMA speed threshold
s_scroll_land_mm = 0.5          scroll gate: per-finger displacement from landing threshold
pointer_gain_table (speed mm/s -> px/mm), log-log interpolation, clamped at both ends:
    (7.5, 3.61) (22.5, 4.75) (40, 5.61) (65, 6.84) (100, 8.17)
    (150, 11.77) (225, 15.78) (335, 21.31) (500, 26.02)
scroll_gain: px/mm = max(4.0, 1.228 * v^0.378)        v = centroid speed of the scrolling fingers
wheel_units_per_px = 40.0 / 10.06                     (1 line = 40 Windows units = 10.06 px)
momentum: lambda = 3.90 1/s, init_factor = 1.12, min_speed_mm_s = 80.0,
          stop_speed_units_s = 240.0, tick_ms = 16.7
max_fingers_v1 = 2 (n > 2 -> 'other'); unit for wheel = 120 = WHEEL_DELTA
```

### 4.3 Semantics checklist (port these exactly — they are the tested v3 model)

Per frame `feed(t_ns, touches, click)` → list of ops:

1. **landing table**: when an id first appears record `(t, x, y)`; remove when it disappears;
   `disp[i] = |pos[i] − land[i]|`.
2. **per-finger EMA speed** (0.75/0.25 per frame): `speed[i] = 0.75·speed[i] + 0.25·|Δpos|/dt`
   (first sample: `speed[i] = v`; new finger: 0). `dt = (t − prev_t)/1e9` (first frame: 0).
3. `moved = { i : speed[i] > 5.0 && disp[i] > 0.5 }`.
4. **owners** (tap class only; irrelevant with `tap_to_click=false`; port for completeness):
   fingers landing within `t_join_ms` of the first finger; `n` = owned count.
5. **driver = the topmost finger** = max by `(y, then earlier landing time, then smaller id)`.
6. **driver change** (also on the first frame): `track = driver`; `vtx = vty = 0`;
   `prev_tpos = none` (no cross-finger velocity spike); `anchor = pos[driver]`;
   `last_move = anchor`; `d1 = 0`; if `pending && n_start == 1` → `origin = anchor`.
7. **click edges** (from the report's `click` bit, `n_all` = all touches in the frame):
   - rising (`n_all > 0 && click && !prev_click`): if mode was scroll/momentum → idle;
     button = right if `n_all ≥ 2` else left; emit `LDown`/`RDown` (why "click-bit");
     `mode = move`; `last_move = pos[track]`; `armed = false`.
   - falling: emit `LUp`/`RUp`; if `n_all > 0` → `mode = move`; `last_move = pos[track]`.
8. **`n_all == 0`**: (tap clicks only if tap mode) → momentum on scroll lift: `v = |centroid
   velocity|`; if `v ≥ 80`: `vel = −units_per_px · g_s(v) · vcy · 1.12`; if `|vel| ≥ 240` →
   `mode = momentum, mom_t = t` else idle; else idle. Release lift-held buttons; reset everything
   (landing table, driver, scroll ids, velocities, `prev_tpos`, `speed`, `prev_pos`, but **not**
   the fractional accumulators `acc_x, acc_y, acc_scroll, acc_hscroll`).
9. **idle** (`n_all > 0`): `if n_owned > 2 → mode = other, n_start = n` else
   `begin(n)` (`mode = pending, n_start = n, t_down = t, origin = (n==1 ? anchor : centroid all),
   disp = d1 = 0, armed = false, scroll_ids = {}, last_c = none, vcx = vcy = vtx = vty = 0`).
   `other`: if `n_owned > 2` → return (no ops); else `begin(n)`.
10. **pending** (`n_start == 1`, tap off): `tp = pos[track]; d1 = |tp − anchor|`; if
    `d1 > 0.85` → `mode = move; last_move = anchor`.
11. **scroll gate**: `(mode == pending || mode == move) && !held && !armed && n_all ≥ 2 &&
    |moved| ≥ 2` → `mode = scroll; scroll_ids = moved; last_c = centroid(scroll_ids);
    vcx = vcy = 0`.
12. **scroll exit**: `mode == scroll && |scroll_ids ∩ ids| < 2` → `begin(1)` then `origin = anchor`
    (pointer resumes anchored after the deadband; pacing of §10 applies).
13. **velocities**: driver: `vtx/vty` EMA (0.75/0.25) from `pos[track] − prev_tpos`; then
    `prev_tpos = pos[track]`. Scroll: `cs = centroid(scroll_ids ∩ ids)`; `vcx/vcy` EMA from
    `cs − last_c`.
14. **emit move** (`mode == move`): if `p != last_move`: `g = pointer_gain(|(vtx,vty)|)`;
    `acc_x += g·(p.x − last_move.x)`; `acc_y += −g·(p.y − last_move.y)`;
    `last_move = p`; `dx = (int)acc_x` (C truncation = Python `int()`), `dy = (int)acc_y`;
    `acc_x −= dx; acc_y −= dy`; if `dx || dy` emit `Move{dx,dy}`. (`why` = "drag" when held, "move"
    otherwise — only a tag, not part of the CSV.)
15. **emit scroll** (`mode == scroll`, `cs` from 13): `dc = cs − last_c`; `g_s = max(4.0,
    1.228·|(vcx,vcy)|^0.378)`; `acc_scroll += −units_per_px·g_s·dc.y`;
    `acc_hscroll += −units_per_px·g_s·dc.x`; emit `VScroll{int(acc_scroll)}`/`HScroll{int(acc_hscroll)}`
    when non-zero (subtract the integer part). Then `last_c = cs`.
16. **momentum tick** (`mode == momentum`, called between frames and after the last frame at
    `tick_ms`): `dt = (t − mom_t)/1e9`; `d = vel·(1 − e^(−λ·dt))/λ`; `vel *= e^(−λ·dt)`;
    `mom_t = t`; `acc_scroll += d`; emit `VScroll{int(acc_scroll)}` if non-zero; if
    `|vel| < 240` → `mode = idle; vel = 0`.
17. **`run_frames`** (for the replay): before each frame, while `mode == momentum` and
    `t_next_tick < frame.t_ns`: `tick(t_next_tick)` with `t_next_tick += 16.7 ms`; then `feed`.
    After the last frame, if `mode == momentum`, keep ticking (up to 2500 ticks) until it ends.
18. **signs**: `dy = −g·Δy_mm` (MT y is up-positive, screen y down-positive);
    `WHEEL` negative when fingers move up; `HWHEEL` negative when fingers move right — exactly
    as in 14/15 above (no extra sign flips).

### 4.4 Replay data (already exported; no Python needed)

`windows/replay/`:

| file | what |
|---|---|
| `synth-vectors.frames.tsv` | the 14 scripted vectors (the same frames `verify/` uses), 2009 frames |
| `synth-vectors.expected.csv` | per-scenario totals for the 16 columns below |
| `guided-20261217-164451.frames.tsv` | real session 1 (5886 frames, 14 steps) |
| `guided-20261217-164451.expected.csv` | its expected totals |
| `guided-ambiguous-20261218-150756.frames.tsv` | real session 2 (7660 frames, 15 steps) |
| `guided-ambiguous-20261218-150756.expected.csv` | its expected totals |
| `windows-20261219.frames.tsv` | first real Windows capture (665 frames, 1 scenario `win-basic`) |
| `windows-20261219.expected.csv` | its expected totals |

Everything in `windows/replay/` is lossless since 2026-12-19: `export_replay.py` writes `t_ms`
with 6 decimals (ns) and coordinates as `%.17g` (round-trip doubles); with the old `%.3f` /
`%.4f` format even the Python reference disagreed with `drag2_right`'s expected row by 1-2
units when fed its own tsv.

Frame line: `scenario <TAB> t_ms <TAB> click(0|1) <TAB> id,x_mm,y_mm;id,x_mm,y_mm...` (empty last
field = no fingers). **A new scenario name starts a fresh recognizer** (like the Swift selftest).
Time `t_ms` is the frame timestamp in ms; `dt` comes from it. `click` is the physical button
state (the recognizer sees the press/release edges).

Expected CSV: `scenario,dx,dy,nmove,npress,nvscroll,vsum,nhscroll,hsum` where `dx,dy` = sum of
`Move` deltas, `nmove` = number of non-zero `Move` ops, `npress` = `LDown`+`RDown` count,
`nvscroll/vsum` = count and sum of `d` of `VScroll` ops, same for HScroll.

`mactouch_recognizer_test.exe selftest <frames.tsv> <expected.csv>`: feed all scenarios, print
the same CSV (or a diff) and exit 0 iff every number matches. Run it on all four pairs (the
fourth is the real Windows capture from `windows/capture2.jsonl`):

```bat
cl /O2 /EHsc /std:c++17 mactouch_recognizer_test.cpp mactouch_recognizer.cpp
mactouch_recognizer_test.exe selftest replay\synth-vectors.frames.tsv                        replay\synth-vectors.expected.csv
mactouch_recognizer_test.exe selftest replay\guided-20261217-164451.frames.tsv              replay\guided-20261217-164451.expected.csv
mactouch_recognizer_test.exe selftest replay\guided-ambiguous-20261218-150756.frames.tsv    replay\guided-ambiguous-20261218-150756.expected.csv
mactouch_recognizer_test.exe selftest replay\windows-20261219.frames.tsv                    replay\windows-20261219.expected.csv
```

(Done 2026-12-19: all four pass with 0 mismatches, 0 missing — see `windows/build_recognizer_test.bat`.)

Spot values to sanity-check by eye (`synth-vectors`): `move1 → -1,3,223,0,0,0,0,0`;
`click1_drag → 101,0,32,1,0,0,0,0`; `right_drag_click → 41,-32,36,1,0,0,0,0`;
`scroll2_slow → 0,0,0,0,116,7,0,0`; `edge_codes → 2239,2417,8,0,0,0,0,0`.

Do **not** proceed to the live engine until all three replay files match exactly.

---

## 5. The engine — `windows/mactouch.cpp` (live, after §4 passes)

Single-file Win32 app (C++17, MSVC), linking `setupapi.lib hid.lib user32.lib advapi32.lib`.
CLI: `mactouch run [--no-suppress] [--no-epp] [--log <file>] [--gain <x>]`, `mactouch selftest ...`
(re-use the test binary), `mactouch replay <frames.tsv> [--log f]` (feed recorded frames through
the same emitter — no device needed), `mactouch stop` (undo suppression + restore settings).

Structure (keep it boring):

1. **Device discovery**: `HidD_GetHidGuid` + `SetupDiGetClassDevs(DIGCF_PRESENT|DIGCF_DEVICEINTERFACE)`;
   for each interface: `SetupDiGetDeviceInterfaceDetail` → open → `HidD_GetAttributes`
   (VID 004C / PID 0265) → `HidD_GetPreparsedData`/`HidP_GetCaps`; pick the collection whose
   `UsagePage == 0xFF00 && Usage == 0x0B` (confirm against E1a — if the page/usage differ on the
   real device, put the real values in `mactouch_config.h`). Remember the interface **path**
   (it changes on re-pair; never cache it across disconnects).
2. **Open + mode switch**: `CreateFileW(path, GENERIC_READ|GENERIC_WRITE,
   FILE_SHARE_READ|FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, nullptr)`;
   `HidD_SetNumInputBuffers(h, 64)`; write feature report `F1 02 01` (`HidD_SetFeature`, 3
   bytes) at start and after every (re)open if E2 showed the mode does not stick.
3. **Reader**: one thread, `THREAD_PRIORITY_TIME_CRITICAL`, `FILE_FLAG_OVERLAPPED`; at least one
   `ReadFile` pending at all times (ring of 2–4 buffers or IOCP; re-arm immediately after
   completion). On completion: `QueryPerformanceCounter` timestamp (store both QPC and
   `t_ns` mapped like the capture format), decode the `0x31` report with the `decode_report`
   from `mactouch_probe.cpp` (already verified on 2009 vectors) into `Frame`, call
   `rec.feed(frame)` → ops → `SendInput`. Nothing else in the reader thread.
4. **Emitter**: every `Move{dx,dy}` → `INPUT_MOUSE` `MOUSEEVENTF_MOVE` with `dx, dy`;
   `LDown/LUp/RDown/RUp` → `MOUSEEVENTF_LEFTDOWN/…RIGHTUP`; `VScroll{d}` → `MOUSEEVENTF_WHEEL`
   with `mouseData = d`; `HScroll{d}` → `MOUSEEVENTF_HWHEEL`. The recognizer already holds the
   fractional remainders, so send its integers verbatim. Momentum comes from `tick` at ~60 Hz —
   run it on a 16.7 ms timer (or a waitable timer) while `mode == momentum`; the moment a new
   touch arrives, feed the frame (the recognizer handles the restart).
5. **Neutralise Windows' pointer curve** (unless `--no-epp`): save `SPI_GETMOUSE` (3 ints) and
   `SPI_GETMOUSESPEED`; set `MouseThreshold1 = 0, MouseThreshold2 = 0, MouseSpeed = 0` (thresholds
   0 disables acceleration; also set `SPI_SETMOUSESPEED` 10) and restore on exit via one exit
   path (`atexit` + `SetConsoleCtrlHandler` + `WM_QUERYENDSESSION` via a hidden window if you
   bother). Log the saved and set values.
6. **Suppression** (unless `--no-suppress`): enumerate the device's collections again; find the
   one with `UsagePage == 0x0001 && Usage == 0x0002` (mouse) of the same VID/PID; get its
   devnode instance id (`SPDRP_HARDWAREID` / the interface path's suffix), then
   `SetupDiCallClassInstaller(DIF_PROPERTYCHANGE, …, DICS_DISABLE | DICS_FLAG_CONFIGSPECIFIC |
   DICS_PROPCHANGE)` (same as `Disable-PnpDevice` from §3; needs admin). Its kernel handle is
   removed → the devnode stops. Re-apply on device arrival/reconnect via
   `CM_Register_Notification` (or periodic re-enumeration as a simpler fallback); on exit,
   re-enable it (`DICS_ENABLE`). The vendor-collection read handle must stay open the whole
   time (keeps the device out of selective suspend — verify per E3).
7. **Reconnect handling**: `CM_Register_Notification(GUID_DEVINTERFACE_HID)`: on
   `DEVICE_ARRIVED` for our VID/PID → re-enumerate, re-open, re-apply mode switch and
   suppression; on `DEVICE_REMOVED`/`QUERY_REMOVE` → cancel the pending read, close, wait.
   Also a watchdog: if no report for N seconds and the device is present → reopen.
8. **Logging** (`--log`): one text line per event: QPC µs, dt µs, n fingers, ids, click, ops
   emitted, rx bytes. Enough to compute end-to-end latency and to eyeball the recognizer on live
   data. A `--replay` mode calls the same `emit()` from recorded frames so the whole pipeline
   can be tested without the pad (and with the desktop visible).

Keep the recognizer free of Windows includes (so `mactouch_recognizer_test.cpp` builds anywhere).

---

## 6. Live verification checklist (with the pad; what to test and when it passes)

Run `mactouch.exe run --log live.txt` (admin for suppression), EPP neutralised.

- [ ] **pointer, one finger**: slow drift and fast sweeps track like the macOS cursor
      (`verify/` was the tuning reference); no acceleration from Windows (compare with EPP on
      for contrast). Tune with `--gain x` if needed — values are the fitted ones, so the default
      `1.0` should feel right.
- [ ] **deadband**: tiny motions (< ~0.85 mm) do nothing; then motion starts.
- [ ] **second finger below the first, moving alone** → nothing happens (cursor does not move);
      **second finger above the first** → it takes the cursor anchored at its landing point
      (no jump); lifting a finger hands over anchored (no jump).
- [ ] **two-finger parallel slide** → scroll (natural: fingers up → content up), pointer stays
      still; a third finger landing mid-scroll changes nothing; lifting one finger ends the
      scroll and the pointer resumes from where it is (no jump).
- [ ] **flick** → scroll + momentum decays (~1.2–1.3 s), stops by itself.
- [ ] **two-finger physical click** → right click at the press edge; **two-finger physical
      click + drag** → right drag (the key gesture); release ends it.
- [ ] **one-finger physical click** → left click; **click + drag** → left drag; release ends it.
- [ ] **click during a scroll** ends the scroll and starts the drag.
- [ ] **drag with two fingers moving**: no scroll while the button is held.
- [ ] **horizontal scroll** (two fingers left/right) → HWHEEL; note smoothness in Chrome/Edge,
      Firefox, Explorer, Notepad (sub-120 deltas; E6 table).
- [ ] **three fingers** → nothing (mode `other`).
- [ ] **latency (E4)**: QPC at `ReadFile` completion vs our injected event timestamp seen by an
      `llMouseHook` (or by comparing our log line with the time the cursor appeared in a
      screen-recorded 240 fps phone video). Record mean/median/p95 and the report interval
      distribution (expect ≈ 10.5–11.1 ms).
- [ ] **reconnect**: power-cycle the pad: re-enumeration, mode switch, suppression all re-applied,
      typing/touching works again without restarting the app.
- [ ] **exit**: `Ctrl-C` / `mactouch stop`: mouse settings restored, mouse collection re-enabled,
      cursor works as a plain inbox mouse again.
- [ ] **reboot**: after restart, is the earlier `Disable-PnpDevice` gone (expected) and does
      everything recover cleanly? (Stage 1 needs a manual start; autostart via Task Scheduler is
      a later nicety.)

Notes for the wheel survey (E6): fill a table app → accepts sub-120 deltas? For the "classic"
controls a sub-notch delta is rounded — decide later whether that is acceptable or a Stage-2
matter.

---

## 7. Bring the results back to the Mac repo

- `windows/findings.md` — E1–E8 answers with the raw `probe-output.txt`, `descriptor.txt`, the
  `read` sample lines, the suppression procedure that worked, the DPI/1:1 numbers, latency
  numbers, wheel survey, reconnect behaviour. Give it to whoever continues on the Mac so
  `MAPPING.md` §1.1 (TO VERIFY items) and `RESEARCH.md` §5 get updated with measured facts.
- copy back the new sources (`windows/mactouch_recognizer.*`, `mactouch.cpp`, the test) and the
  binary build line; `run_tests.sh` on the Mac only tests the Python side — the Windows test is
  `mactouch_recognizer_test.exe selftest ...`.
- if any constants had to change, change them in `analysis/recognizer.py` + `windows/mactouch_config.h`
  together and re-export the replay expected CSVs (`analysis/export_replay.py`, on the Mac).

---

## 8. Order of work (tick as you go)

1. [ ] Install Build Tools 2022 (C++ workload) → `cl` works in the x64 Native Tools prompt.
2. [ ] Copy repo to `C:\mactouch`; build the probe; `decode vectors.txt` → `2009 / 0 mismatches`.
3. [ ] E1: `probe` + `desc` → record collections, which one has `0x31`, its input length, the
       `0xF1` feature (write `findings.md`).
4. [ ] E2: `read` without / with `--mode-switch` → frames decoded, mode-switch behaviour recorded.
5. [ ] E5: `inject` + registry/EPP values → 1:1 behaviour noted.
6. [ ] E3: disable the mouse collection (`Disable-PnpDevice`), confirm cursor frozen + frames
       flowing, re-apply behaviour after reconnect. **If this fails, pause and decide Stage 2.**
7. [x] Port the recognizer (`mactouch_recognizer.*`, `mactouch_config.h`) with the test harness;
       pass all three replay files exactly. (2026-12-19: done, plus a 4th pair from the real
       Windows capture `windows-20261219`; all four pass `selftest` with 0 mismatches.)
8. [ ] Build `mactouch.cpp` (discovery → reader → recognizer → emitter, EPP neutralised), test
       `--replay` on the synth vectors with the real emitter (watch the cursor).
9. [ ] Add suppression + reconnect handling + clean exit.
10. [ ] Run the live verification checklist (§6) with the pad; record latency (E4) and wheel
        survey (E6).
11. [ ] E7 only if a driver is on the table: `Confirm-SecureBootUEFI`, `bcdedit /enum {current}`
        (testsigning), `bcdedit /set testsigning on` + reboot (Secure Boot off is acceptable).
12. [ ] E8 optional: install `vitoplantamura/MagicTrackpad2ForWindows` briefly as the "Windows
        PTP reference" to record what its gesture engine does for the same gestures — then
        uninstall it.
13. [ ] Bring back `findings.md` + sources; update `MAPPING.md` §1.1 and `RESEARCH.md` §5.

---

## 9. Risks and fallbacks (short)

- **Suppression (E3) is the only existential risk.** Fallback: Stage 2 = KMDF HID upper filter
  dropping the mouse collection's reports (test-signing, Secure Boot off — allowed), engine
  unchanged in user-mode.
- **Sub-120 wheel deltas** are ignored/rounded by old Win32 controls — accept, or Stage-2 kernel
  injection of fine wheel (only if it really bothers you).
- **Windows may scale injected moves with DPI**: verify E5 on 100 % scaling, then check
  125/150 % and multi-monitor; the recognizer's px are "100 % DPI" px — keep that assumption
  explicit in `mactouch_config.h`.
- **BT reconnects**: paths change, mode switch may be lost, devnode may re-enable — handled by
  the reconnect logic (§5.7) and verified in §6.
- **A Windows update / Tiny10 image change** that removes `hid.lib`/`setupapi` stubs is unlikely
  (they ship in the SDK); nothing in this design installs or replaces a system driver.
