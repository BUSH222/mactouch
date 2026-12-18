# Research brief — running a macOS-feel Magic Trackpad 2 translation layer on Windows (Boot Camp)

Target machine: iMac (Retina 4K, 21.5-inch, 2019, Intel), Boot Camp Windows 10 "Tiny10".
Capture machine (step 1): this iMac under macOS 15.8.3 (24H241), Magic Trackpad 2 over Bluetooth
(`VID 0x004C / PID 0x0265`, firmware 3.1.8, model A1535 Lightning).

This brief covers the Windows side: what the OS sees, what already exists, the three viable
architectures, and a concrete recommendation. The companion documents are `MAPPING.md`
(report → gesture → Windows output spec) and `README.md` (tools).

---

## 0. Bottom line

1. **Everything that exists today turns the trackpad into a Windows Precision Touchpad (PTP).**
   The signed open-source driver chain `imbushuo/mac-precision-touchpad` (Bluetooth support added
   in 2021) and its actively maintained fork `vitoplantamura/MagicTrackpad2ForWindows`, the
   commercial Magic Utilities, and Apple's own Boot Camp 6.1.5 driver all do the same thing: a
   HID filter driver rewrites the trackpad's vendor reports into a digitizer/touchpad top-level
   collection, and **Windows' own gesture engine** supplies pointer acceleration, scroll inertia,
   tap-to-click, two-finger right click and two-finger right-drag.
   That gives a *good* feel — it is exactly Windows' precision-touchpad feel — but it is not
   macOS' feel, and none of those implementations expose macOS' curves or state machine for
   tuning.
2. **The only way to get macOS' feel is to own the state machine and the curves in our code**:
   read the raw `0x31` touch report, suppress the trackpad's native mouse output, run a
   macOS-shaped recognizer, inject mouse/wheel/button input.
3. **Recommended path (staged):**
   - **Stage 0 (baseline, day 1 on Windows):** install `vitoplantamura/MagicTrackpad2ForWindows`
     (or the Boot Camp 6.1.5 driver) so the pad is usable and so we have a reference for what
     Windows reports for this device. Keep it installed while developing; remove/uninstall it
     when our layer is ready (they conflict).
   - **Stage 1 (our layer, user-mode reference implementation):** HID `ReadFile` on the vendor
     collection + suppress the inbox "HID-compliant mouse" collection + `SendInput`. This is
     where the macOS control law gets built and tuned; it needs no driver, no signing, and is
     fully testable against the macOS captures from step 1.
   - **Stage 2 (if Stage 1 shows double-input or latency problems):** move *only* suppression
     and injection into a small KMDF HID upper filter (fork of `AmtPtpHidFilter`), keeping the
     recognizer/curves in user-mode and talking to the driver by inverted-call IOCTL. Latency is
     not expected to be the reason (the BT report interval dominates, §4.4); robustness and the
     double-input problem are.
4. The hard limits we cannot engineer away: **≈90–95 Hz report rate over Bluetooth** (≈10.5–11.1 ms
   per frame) and the display cadence. For "regular work + light gaming" this is fine for
   pointing/scrolling; it is not a 1000 Hz gaming mouse.
5. **Decision (2026-12-18): Route B — build the Stage 1 user-mode translation layer first.**
   The user has tried several Precision Touchpads: Windows' default curves were not satisfactory
   and right-click-and-drag was missing in some — i.e. Route A's "Greek gifts" (Windows' gesture
   engine) are exactly what is being rejected. Route B is the only route that puts the fitted
   macOS curves and state machine (`MAPPING.md` §3) in our code. Stage 0 (install
   `vitoplantamura/MagicTrackpad2ForWindows` or Boot Camp's driver) stays a day-1 stopgap only;
   Stage 2 (kernel filter) is deferred until the suppression method (see the step-2 checklist
   item on the mouse TLC devnode) proves unreliable. The Windows-side port is mechanical: the
   decoder is already validated in `windows/mactouch_probe.cpp` and the recognizer exists as
   `analysis/recognizer.py` (+ its Swift port in `verify/`).

---

## 1. What the device is, and what Windows sees of it

### 1.1 Link and transport

- Classic Bluetooth HID (HID over L2CAP), paired like any BT input device. Windows 10/11 pairs
  the Magic Trackpad 2 without extra software. (When charging over Lightning/USB-C the same
  device exposes USB HID with report id `0x02` instead of the BT id `0x31` — see §1.3.)
- Inbox behaviour without a special driver: Windows classifies the pad as a basic Bluetooth
  mouse. One-finger pointer movement and the physical click work; **two-finger scrolling and
  gestures do not** because the touch collection is vendor-defined and no inbox driver parses
  it. Magic Utilities' own product page even leads with "Your Magic Trackpad is not scrolling
  on Windows? Our driver makes any Magic Trackpad scroll on Windows"
  (<https://www.magicutilities.com/magic-trackpad/features>); second-source summaries agree that
  pairing alone leaves you with basic mouse behaviour.
- Device sets: BT product id `0x0265`, USB `0x05AC:0x0265`, USB-C 2024 model `0x05AC:0x0324`
  (from `vitoplantamura` `AppleDefinition.h`). On Windows the vendor collection devnode carries
  hardware ids of the form `HID\VID_004C&PID_0265&Col0X` (BT) / `HID\VID_05AC&PID_0265&Col0X`
  (USB) under a `BTHENUM\…` (or `USB\…`) parent — verify the exact suffixes when we enumerate
  in step 2.

### 1.2 The reports that matter (protocol summary; details in `MAPPING.md`)

| report id | direction | meaning | evidence |
|---|---|---|---|
| `0x31` | input, BT | touch frame: 4-byte prefix (`clicks` byte + 12-bit device timestamp) then N × 9-byte touches | Linux `hid-magicmouse.c`: `TRACKPAD2_BT_REPORT_ID 0x31`, "four bytes of prefix, and N*9 bytes of touch data" |
| `0x02` | input, USB | same touch record layout with a 12-byte prefix | Linux `TRACKPAD2_USB_REPORT_ID 0x02`; `vitoplantamura`/`imbushuo` `HOFFSET_TYPE_USB_5 = 6 × USHORT` |
| `0xF7` | input | "double report": wraps two reports in one transfer (`b1` = length of first) | Linux `DOUBLE_REPORT_ID 0xf7` |
| `0xF1` | feature (BT) | write `02 01` to switch the pad from mouse mode to multitouch mode at start-up | Linux `magicmouse_enable_multitouch`: `feature_mt_mouse2[] = {0xF1, 0x02, 0x01}`; `imbushuo` patch: `reportId = 0xF1; buffer = {0xF1, 0x02, 0x01}` then `IOCTL_HID_SET_FEATURE` — log line "Changed trackpad status to multitouch mode" |
| `0x02` | feature (USB) | write `01 00 00` for the same mode switch | `imbushuo` patch (USB branch); Linux `feature_mt_trackpad2_usb[] = {0x02, 0x01}` |
| `0x90` | input | status + battery: 3 flag bits (usage 0x84/0x61, 0x85/0x44, 0x85/0x46) + 1 byte battery level (`0x85/0x65`) on the macOS-resubmitted multi-touch interface | HID descriptor dump from this iMac (`capture/probes`, report 0x90 of interface 0xFF00/0x0B) |
| `0x22`, `0x23` | feature | haptic feedback parameters ("silent click" / click pressure) | Linux LKML patch "HID: magicmouse: add haptic click configuration for Magic Trackpad 2" (2026); dos1's reverse-engineering, used by `vitoplantamura` for haptics control |

**Important caveat.** On macOS the raw BT HID descriptor is *not* visible to user space: the
Apple driver consumes it and republishes virtual `IOHIDResource` interfaces (usage page
`0xFF00`, usage `0x0B` with report ids `0xE0`/`0x9A`/`0x90`; a "mouse" interface; a vendor
`0xFF00/0x0D` control interface with report `0x3F` responses / `0x53` commands). None of these
carry the raw `0x31` touch stream. That is why step 1 captures finger ground truth through
`MultitouchSupport.framework` (decoded contacts) and macOS' interpreted events through a
`CGEventTap`, and why the device's own report descriptor still has to be dumped on Windows
(first item of the step-2 checklist, §5). The fact that mainline Linux's HID core accepts report
`0x31` implies the device's real descriptor declares it (HID core drops undeclared report ids).

### 1.3 Polling rate and latency floor

- Magic Trackpad 2 emits touch reports at **≈90–95 Hz** (≈10.5–11.1 ms per report). Reported as
  95 Hz for the Lightning model in `vitoplantamura/MagicTrackpad2ForWindows` issue #18 ("The
  polling rate of the Magic Trackpad 2 has been 95 Hz for sometime. With MacOS 16+ polling rate
  has increased…" — i.e. macOS 26 raises it on newer firmware) and ~90 Hz in several community
  measurements. Built-in MacBook trackpads are ≈125 Hz by comparison.
- Whatever the Windows layer does, the pointer cannot update faster than the report cadence.
  A Bluetooth link also adds its own scheduling jitter (sniff intervals), which we should
  measure on the target machine with an ETW/QPC timestamp at `ReadFile` completion.

---

## 2. Prior art (so we don't reinvent it)

| project | what it is | transports | signing / install | relevance |
|---|---|---|---|---|
| [`imbushuo/mac-precision-touchpad`](https://github.com/imbushuo/mac-precision-touchpad) | Windows Precision Touchpad driver for Apple trackpads; BT Magic Trackpad 2 support added in commit `734b084` (2021) via the KMDF **PTP HID filter** `AmtPtpHidFilter` (reads vendor reports, emits a PTP digitizer collection) | USB (UMDF), SPI/T2 + BT (KMDF) | WHQL/EV-signed releases; README: "Proper WHQL and EV dual-signed packages will be released manually" | canonical open-source implementation; the filter driver is the natural fork base for Stage 2 |
| [`vitoplantamura/MagicTrackpad2ForWindows`](https://github.com/vitoplantamura/MagicTrackpad2ForWindows) | signed fork of the above: adds BT, USB-C model, battery level, haptic feedback control, pointer-precision options, a control panel | USB + BT | Win11: Microsoft-signed package; Win10 AMD64: self-signed package | best Stage 0 baseline; its source is a working reference for mode switching, report parsing and PTP report layout for TP2 |
| [Magic Utilities](https://www.magicutilities.com/magic-trackpad/features) (commercial) | driver + app: tap-to-click with 1/2/3 fingers, 3-finger drag (left/middle/right), custom button areas, middle click, adjustable scroll/swipe sensitivity, silent clicking, click pressure, "pixel based, butter smooth" scrolling, back/forward swipe, battery, BootCamp-compatible; drivers "cross-signed by Microsoft and support UEFI Secure Boot" | USB + BT, all Magic Trackpads | commercial, MS cross-signed | feature benchmark; confirms the PTP-style feature set is the state of the art |
| Apple Boot Camp 6.1.5 | official driver for Magic Trackpad 2 / T2 trackpads (per imbushuo README: "Bootcamp 6.1.5 offers official driver for T2-based model and Magic Trackpad 2") | USB + BT | Apple-signed | the "do nothing" baseline on Boot Camp; behaviour is PTP-like and conflicts with the others |
| [Linux `hid-magicmouse`](https://github.com/torvalds/linux/blob/master/drivers/hid/hid-magicmouse.c) | in-kernel decoder for the `0x31`/`0x02` reports (the layout we implement) | USB + BT | n/a | protocol ground truth |
| [`mwyborski/Linux-Magic-Trackpad-2-Driver`](https://github.com/mwyborski/Linux-Magic-Trackpad-2-Driver) | original out-of-tree TP2 driver; issue thread holds dos1's haptics reverse engineering | USB | n/a | haptic/pressure feature reports |
| [`philpax/magic-trackpad-2-linux-userspace`](https://github.com/philpax/magic-trackpad-2-linux-userspace) | user-space TP2 reader + documentation (recent, LLM-assisted) | user-space | n/a | second opinion on the report format if we hit ambiguities |

Take-aways:
- The parser and the mode switch are solved problems; the source of both open implementations is
  available to copy from (check licences: imbushuo is MIT-style — confirm before reuse).
- **Nobody in this list replicates macOS' control law.** They all hand finger data to Windows and
  let Windows decide the feel. That is the gap this project fills.

---

## 3. Route A — the standard route: present a Precision Touchpad (PTP)

What Windows requires of a PTP (Microsoft docs,
[Windows Precision Touchpad Collection](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-windows-precision-touchpad-collection),
[sample report descriptors](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-sample-report-descriptors),
[tuning guidelines](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-tuning-guidelines)):

- Top-level collection: digitizer usage page `0x0D`, usage `0x05` (Touch Pad).
- Input report(s): contact id (`0x51`), X/Y (`0x30`/`0x31`), Tip (`0x42`), Confidence (`0x47`)
  mandatory; Pressure/Width/Height optional; scan time, contact count, button 1, etc.
- Feature reports: device capabilities (`0x55` max contacts, `0x59` button type), certification
  status (vendor page `0xFF`, usage `0xC5`), optional latency-mode hint.
- Windows then provides: pointer motion (with Windows' "Enhance pointer precision" curve),
  two-finger scrolling with Windows' inertia, tap-to-click, two-finger tap = secondary click,
  two-finger tap-and-drag = secondary drag, pinch, three/four-finger gestures, and the
  Settings → Bluetooth & devices → Touchpad page. `imbushuo`'s filter emits a 5-contact
  descriptor using logical max 7612 per axis and X/Y calibration `-3678…3934`, `-2479…2586`.

Pros: native, in-kernel, no user-mode hop, gestures free, signed binaries already exist, battle
tested on this exact hardware family.
Cons:
- **You inherit Windows' feel.** The shape of the pointer acceleration curve, the scroll
  acceleration and inertia, the tap timeout, the drag slop and the right-drag recognition are
  Windows' constants, not macOS'. There is no documented way to feed your own curve into the
  PTP gesture engine. The tuning guidelines only expose registry knobs (e.g. sensitivity) on
  devices that opt in.
- Kernel driver development and signing: KMDF, WHQL/attestation, or test-signing (+ Secure Boot
  off). `vitoplantamura` bought an EV certificate (485 €) because Microsoft's signing requires
  an organization; his Win10 build is self-signed (test-signing or manual trust), Win11 is
  Microsoft-signed. On Tiny10 expect to verify Secure Boot / test-signing state first.
- BT reconnect/pairing quirks (imbushuo's patch message: "Pairing might take a disconnect to
  complete due to the state machine in Windows HID stack").

This route is the right **baseline**, not the product.

---

## 4. Route B — own the feel: user-mode translation layer

### 4.1 Reading the raw reports on Windows

Windows exposes every top-level collection of a HID device as its own device interface. We open
the vendor collection (page `0xFF00`, usage `0x0B` — to be confirmed on Windows in §5.1) with
plain HID APIs:

```cpp
// sketch — C++/Win32
GUID hid = {0}; HidD_GetHidGuid(&hid);
HDEVINFO set = SetupDiGetClassDevs(&hid, nullptr, nullptr, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
// for each interface: SetupDiEnumDeviceInterfaces -> SetupDiGetDeviceInterfaceDetail -> path
HANDLE h = CreateFileW(path, GENERIC_READ | GENERIC_WRITE,
                       FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
                       FILE_FLAG_OVERLAPPED, nullptr);
HIDD_ATTRIBUTES attr; HidD_GetAttributes(h, &attr);       // 0x004C / 0x0265
PHIDP_PREPARSED_DATA pp; HidD_GetPreparsedData(h, &pp);
HIDP_CAPS caps; HidP_GetCaps(pp, &caps);                  // caps.UsagePage == 0xFF00, caps.Usage == 0x0B
HidD_SetNumInputBuffers(h, 64);                           // default 32; keep a deeper queue
// mode switch if the pad is still in mouse mode:   feature report 0xF1 02 01 (BT)
//   UCHAR f[3] = {0xF1, 0x02, 0x01}; HidD_SetFeature(h, f, 3);
// overlapped read loop: ReadFile(h, buf, caps.InputReportByteLength, nullptr, &ov);
//   buf[0] is the report id (0x31), then the payload as in MAPPING.md
```

Notes:
- The input report buffer returned by `ReadFile` includes the report id as byte 0 for devices
  that use report ids; `caps.InputReportByteLength` is the max size (the touch report is
  variable-length: `4 + 9·N`, N = 0…15).
- Keep the read pending at all times (one buffer per outstanding `ReadFile`, or a ring of
  several with `OVERLAPPED` + IOCP); use `FILE_FLAG_OVERLAPPED` and `SetThreadPriority(
  THREAD_PRIORITY_TIME_CRITICAL)` on the reader. Never do anything in the reader except
  timestamp (`QueryPerformanceCounter`) + enqueue.
- WinUSB is not needed and not appropriate for HID collections.
- Handle `WM_DEVICECHANGE` / `CM_Register_Notification` for BT disconnects: device interface
  paths change on re-pairing; re-enumerate and re-open.
- HID devices are shared: other handle holders (inbox mouse driver, Magic Utilities app) still
  receive reports; our reads do not steal them.

### 4.2 The double-input problem (suppression)

The inbox stack will already be driving the cursor from the trackpad's mouse collection (and
synthesizing left clicks from the physical click bit). If we also inject our own pointer
motion the cursor moves twice as far. We need the trackpad's native mouse output to stop
reaching the input queue. Options, in order of increasing effort:

1. **Disable the mouse TLC devnode** (no driver, admin only): find the device interface whose
   hardware id matches `HID\VID_004C&PID_0265&Col0x` **and** whose `HidP_GetCaps` shows
   `UsagePage == 0x01, Usage == 0x02`, then call `SetupDiCallClassInstaller(DIF_PROPERTYCHANGE,
   …)` with `DICS_DISABLE`. The vendor collection is a separate devnode and should keep
   streaming, and our open handle on it keeps the device awake. Re-apply on every reconnect
   (the devnode can come back on BT re-pair). *Unverified on this machine — experiment 5.3.*
   Caveat: disabling a devnode can cause Windows to power down the parent if nothing else holds
   it — our reader handle prevents that.
2. **HID upper filter driver** (device-specific): a tiny KMDF filter attached via INF
   (`UpperFilters`) that drops input reports coming from the mouse collection and lets the
   vendor collection through; optionally also implements §4.3's kernel injection. Needs
   signing (test-signing or attestation), but no WHQL if we accept test-signing.
3. **Interception** ([oblitum/Interception](https://github.com/oblitum/Interception)): a
   keyboard/mouse class filter that lets user-mode code observe and **drop** events per device.
   Mature and used widely; installs its own kernel driver (check its current signing status and
   licence before shipping it as a dependency).
4. **Recolour the device** as PTP: that is Route A (Windows' feel).

There is no supported "exclusive open" for a HID collection that would make the inbox mouse
driver let go — the mouse function driver loads because of the collection's usage, not because
of who holds a handle.

### 4.3 Injection (`SendInput`) and the details that bite

```cpp
INPUT in{}; in.type = INPUT_MOUSE;
in.mi.dwFlags = MOUSEEVENTF_MOVE;           // relative; dx/dy ints
in.mi.dx = (LONG)acc_dx;                    // accumulate fractional remainders in double
in.mi.dy = (LONG)acc_dy;
SendInput(1, &in, sizeof(INPUT));
```

- **Pointer acceleration is applied by Windows, not by you.** With "Enhance pointer precision"
  on, relative `MOUSEEVENTF_MOVE` goes through the system mouse curve (`SPI_GETMOUSE`: two
  thresholds + acceleration, plus `SPI_GETMOUSESPEED` 1…20). To make our own macOS-shaped curve
  the only curve, run 1:1: read current `SystemParametersInfo(SPI_GETMOUSE)` / speed, set
  `MouseThreshold1 = MouseThreshold2 = 0` and speed 10 while the layer runs, restore on exit
  (or instruct the user to turn "Enhance pointer precision" off). With acceleration off the
  mapping is linear (speed/10 scaling; verify the exact scale on the target machine with a
  loop-back measurement).
- **Fractional accumulation**: keep `double` remainders for dx/dy (and scroll) and only send
  integer parts; otherwise slow movements stall or drift.
- **Buttons**: `MOUSEEVENTF_LEFTDOWN/RIGHTDOWN` + `…UP`. A drag is button-down → moves → up.
  `SendInput` cannot set click-count; the OS derives it from timing.
- **Wheel**: `MOUSEEVENTF_WHEEL` with `mouseData` = signed multiple of `WHEEL_DELTA` (120) per
  notch; `MOUSEEVENTF_HWHEEL` for horizontal. Windows' own docs define `mouseData` as "amount
  of wheel movement" and `WM_MOUSEWHEEL` as "multiples or divisions of WHEEL_DELTA"
  ([MOUSEINPUT](https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-mouseinput),
  [WM_MOUSEWHEEL](https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-mousewheel)).
  High-resolution wheels send values smaller than 120 and applications accumulate them
  (see the granular-delta behaviour documented in
  [pynput issue #665](https://github.com/moses-palmer/pynput/issues/665) and the
  [WHEEL_DELTA history](https://devblogs.microsoft.com/oldnewthing/20130123-00/?p=5473/)).
  Consequence: sub-notch injection gives smooth scrolling in Chromium/Electron/Firefox and in
  most modern shells, but classic Win32 controls (Notepad, some list views) may ignore deltas
  under 120 or round to notches. This is the one "feel" gap of the user-mode route that has no
  perfect workaround; Route A (PTP) delivers native precise scrolling instead.
- **Secondary drag (the important gesture)**: nothing special on the injection side — emit
  `RIGHTDOWN`, then relative moves, then `RIGHTUP`. The work is in the recognizer (when to
  press: at tap-release vs after a hold; see `MAPPING.md`).
- **Games / anti-cheat**: events injected by `SendInput` are flagged (`LLMHF_INJECTED` /
  `LLMHF_LOWER_IL_INJECTED`) and Raw Input consumers may treat them differently from hardware
  input; some anti-cheat refuses them. If that matters, the same events can be injected in
  kernel mode through the mouse class service (`MouClassService`) from the Stage-2 filter,
  which produces un-flagged input. Verify per application; do not assume.

### 4.4 Latency budget (what matters, what doesn't)

| term | size | note |
|---|---|---|
| BT report interval | **≈10.5–11.1 ms** | 90–95 Hz; hard floor for every architecture |
| BT link jitter / reconnect | few ms, variable | Bluetooth sniff mode scheduling; measure with QPC timestamps |
| read loop wake-up → state machine → `SendInput` | ≈0.1–1 ms | user-mode, overlapped I/O, time-critical thread |
| kernel-side translation (Route A or Stage 2) | saves a fraction of the above | not the dominant term |
| cursor → display | 1 frame + DWM | 16.7 ms @60 Hz, 6.9 ms @144 Hz; dominant after polling |

So the user-mode hop is *not* where the latency is; an 11 ms sampling interval and the panel
are. For "light gaming" a 90–95 Hz pointing device is usable; the layer's overhead won't make
or break it. If a kernel path is desired later, the reason will be suppression robustness and
injected-flag avoidance, not the 1 ms.

### 4.5 Signing, Secure Boot, Tiny10

- Test-signing a KMDF driver: `bcdedit /set testsigning on` (needs an elevated cmd; reboot).
  It requires Secure Boot to be off (`Confirm-SecureBootUEFI` in PowerShell; on Boot Camp
  Macs with UEFI the state must be checked on the machine). Tiny10 is a modified Windows 10
  image: `bcdedit`, `pnputil /add-driver x.inf /install` still work; Windows Update-signed
  packages (`vitoplantamura` Win11 build is Microsoft-signed; Boot Camp's Apple driver is
  Apple-signed) install without test mode. `vitoplantamura`'s Win10 package is self-signed —
  read its README for the certificate step.
- Our user-mode Stage 1 needs no signing, no admin for the engine itself (admin only to
  disable the mouse TLC once).

### 4.6 Proposed architecture

```
                 Bluetooth HID (L2CAP)  —≈90–95 Hz reports—
                           │
                 Windows HID class driver
                ┌──────────┴───────────┐
   TLC mouse (page 1/2)      TLC vendor (0xFF00/0x0B, report 0x31)
        │  inbox mouhid              │  ReadFile (overlapped)
        │  → cursor, click           ▼
        │                   ┌──────────────────────────────┐
   SUPPRESS §4.2 ─────────▶│  mactouch engine (user-mode) │
   (DICS_DISABLE / filter) │  decoder → recognizer →      │
                           │  macOS curves (pointer,      │
                           │  scroll+momentum) → emitter  │
                           └──────────────┬───────────────┘
                                          │ SendInput (move / buttons / wheel)
                                          ▼
                                   Windows input queue
```
Stage 1: suppress = option 1; Stage 2: suppress + inject inside the filter, engine stays in
user-mode (IOCTL inverted call), or engine moves into the driver if measurements demand it.

---

## 5. Step-2 experiment checklist (in order; each has a pass criterion)

1. **Dump the device as Windows sees it.** Enumerate all TLCs of `VID_004C&PID_0265`: usage
   page/usage, report id list, `InputReportByteLength`, full report descriptor (e.g.
   `HidD_GetPreparsedData` + `IOCTL_HID_GET_REPORT_DESCRIPTOR`, or a HID descriptor tool).
   *Pass:* we know which TLC carries `0x31`, its declared length, and whether a `0xF1`
   feature/report exists. Save the hex descriptor in `windows/`.
2. **Confirm raw touch reports arrive with no Apple/driver software installed**, and that the
   pad starts in mouse mode until the `0xF1 02 01` feature is written. *Pass:* decoded frames
   match the Linux layout for a single-finger slide.
3. **Check double input / suppression option 1**: with our reader open, disable the mouse TLC
   devnode (DICS_DISABLE), then touch the pad: cursor must stay still, our frames must keep
   arriving. Also check selective suspend (device must not sleep while reader holds handle) and
   re-apply after BT reconnect / reboot. *Pass:* no native cursor motion, no dropped stream.
4. **Measure end-to-end latency**: QPC timestamp at `ReadFile` completion vs timestamp logged in
   an `llMouseHook`/Raw Input watcher of our own injected event; plus a 240 fps phone-camera
   test for motion-to-photon. *Pass:* numbers for the latency table, and report-interval
   distribution.
5. **Check pointer 1:1 mode**: set/restore mouse params via `SystemParametersInfo`, verify
   100 injected counts → 100 px on a 100% DPI single-monitor setup, then with DPI scaling and
   multi-monitor.
6. **Wheel smoothness survey**: which target apps accept sub-120 deltas (Chrome, Firefox,
   Explorer, Office, Notepad, your games). *Pass:* a table; decides whether Stage 2 needs
   kernel-native scroll or PTP.
7. **Check test-signing/Secure Boot/Tiny10 state** if Stage 2 is on the table: `Confirm-
   SecureBootUEFI`, `bcdedit /enum {current}` (`testsigning` line).
8. **Reference behaviour**: install `vitoplantamura`'s driver (or Boot Camp's) and record what
   Windows' PTP engine does for the same gestures; useful as a comparison for our curves.

---

## 6. Answers from the user (2026-12-17, decide before Stage 2)

- **Test-signed / self-signed driver is fine — Secure Boot off is acceptable** on the Tiny10
  machine. So both open-source driver routes are viable: `vitoplantamura`'s Win10 self-signed
  package or our own test-signed KMDF filter (Stage 2). No WHQL/EV certificate is needed.
- **No kernel-level anti-cheat in use.** The `LLMHF_INJECTED` flag on `SendInput` events and
  Raw Input consumers are therefore not a blocker for Stage 1; kernel injection (`MouClassService`)
  can stay an optional refinement rather than a requirement.
- **The layer is always used with the trackpad** — no need for a "plain mouse when the engine is
  stopped" coexistence mode; the mouse TLC can be suppressed permanently by the layer (Stage 1:
  re-applied per reconnect/reboot; Stage 2: dropped in the filter).

Still open (not answered, default chosen in the docs): which apps to include in the wheel
smoothness survey (§5 item 6) and whether the "gain scale" of the pointer should be re-fitted if
the macOS pointer-speed slider ever changes.

## 7. Sources

- Linux `hid-magicmouse.c` (report ids, 4/9/12-byte layout, touch decode, calibration, mode
  switch): <https://github.com/torvalds/linux/blob/master/drivers/hid/hid-magicmouse.c>
- `imbushuo/mac-precision-touchpad` README and commit `734b084` (PTP filter for Bluetooth TP2,
  mode switch `0xF1 0x02 0x01`, header/finger offsets `HOFFSET_TYPE_BTH_5 = 4`,
  `FSIZE_TYPE5 = 9`, `BOFFSET_TYPE5 = 1`, calibration `-3678…3934`, `-2479…2586`):
  <https://github.com/imbushuo/mac-precision-touchpad> ,
  <https://github.com/imbushuo/mac-precision-touchpad/commit/734b084b365b6168234049a8a61e569ae5ab19ca>
- `vitoplantamura/MagicTrackpad2ForWindows` README + `AppleDefinition.h` (signed fork, Win10
  self-signed / Win11 Microsoft-signed, haptics, battery, polling-rate issue #18):
  <https://github.com/vitoplantamura/MagicTrackpad2ForWindows>
- Magic Utilities Magic Trackpad features / compatibility pages:
  <https://www.magicutilities.com/magic-trackpad/features> , <https://www.magicutilities.com/>
- Microsoft: Windows Precision Touchpad collection, sample descriptors, tuning guidelines:
  <https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-windows-precision-touchpad-collection> ,
  <https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-sample-report-descriptors> ,
  <https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-tuning-guidelines>
- Microsoft: `MOUSEINPUT`, `WM_MOUSEWHEEL`, `SystemParametersInfoW`:
  <https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-mouseinput> ,
  <https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-mousewheel> ,
  <https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-systemparametersinfow>
- Granular wheel deltas: <https://github.com/moses-palmer/pynput/issues/665> ,
  <https://devblogs.microsoft.com/oldnewthing/20130123-00/?p=5473/>
- Interception: <https://github.com/oblitum/Interception>
- Haptics: LKML "[PATCH v2] HID: magicmouse: add haptic click configuration for Magic Trackpad
  2" (feature reports 0x22/0x23), <https://lkml.iu.edu/2605.1/13417.html>
- Community polling-rate reports: <https://github.com/vitoplantamura/MagicTrackpad2ForWindows/issues/18>
