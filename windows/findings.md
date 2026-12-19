# windows/findings.md — Windows machine survey (E1–E3, first pass)

Date: 2026-12-18. Machine: `DESKTOP-5Q9CI97` (iMac 2019 Boot Camp), Windows 10 Enterprise LTSC
2021 10.0.19044.3031 x64 (Tiny10 base), i5-8500, 16 GB, Radeon Pro 560X, single display
4096×2304 at 192 DPI (200 % scaling). User `admin` (member of Administrators, UAC on; `hermes`
shell itself is not elevated — every admin step below was run from an elevated child process).

## 0. Toolchain installed

`winget install Microsoft.VisualStudio.2022.BuildTools` (17.14.47, winget source) with
`--override "--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"`:

- MSVC `14.44.35207` (`cl` 19.44.35230, x64), Windows SDK `10.0.26100.0`.
- No VS IDE / cmake / ninja / python.org Python / Wireshark on the machine (only Hermes'
  bundled Python 3.14.9, Git for Windows and winget).

Build line fixes needed against the step-1 sources:

- `mactouch_probe.cpp` needs `user32.lib` (SendInput): `cl /O2 /EHsc mactouch_probe.cpp /link setupapi.lib hid.lib user32.lib`.
- `IOCTL_HID_GET_REPORT_DESCRIPTOR` is a kernel-mode HID ioctl and is not declared in the
  user-mode SDK headers → probe now defines it as `0x000B0007` if missing. (Still fails from
  user mode, see E1.)
- `probe` now falls back to opening a collection with access 0 when rw open fails, so the
  mouhid-owned mouse collection is listed with its caps.
- `mactouch_probe.exe decode vectors.txt` → `vectors: 2009  mismatches: 0  -> ALL OK`.

## 1. Boot Camp driver: this machine was NOT in the inbox state

Boot Camp 6.1.7800.2 auto-installed Apple's trackpad filter: `oem3.inf` = `appletpp64.inf`
("Apple Multi-Touch Pro", `appletpp.sys`), bound as a **LowerFilters** entry on the BT HID
devnode `BTHENUM\{00001124-...}_VID&0001004C_PID&0265\7&200747E8&0&187EB96A0F0A_C00000000`.
With it bound, the trackpad exposed exactly **one** HID collection to user mode:

- `page=0001 usage=0002` (mouse), `in=95 out=0 feat=0`, product "Magic Trackpad", hardware id
  `HID\{00001124-...}_VID&0001004C_PID&0265\8&30C4FCAB&0&0000` (no `&ColNN` suffix), class Mouse,
  driver `msmouse.inf`/`mouhid`. The vendor collection was absent. (`GENERIC_READ` open of that
  collection is denied by mouhid: error 5; access-0 open works for caps/strings.)

Removal (elevated): `pnputil /delete-driver oem3.inf /uninstall /force` →
`Driver package uninstalled. Driver package deleted successfully.`, service `appletpp` STOPPED
and gone from `pnputil /enum-drivers`. `Bootcamp.exe` / `BootCampService` / `AppleOSSMgr` keep
running (harmless; they do not claim the trackpad). The trackpad re-enumerated under inbox
`hidbth` immediately as two collections (below) and works as a plain inbox mouse again.

## 2. E1 — collections with inbox hidbth (after removing appletpp)

`mactouch_probe.exe probe --vid 04C --pid 0265` (full output in `probe-output.txt`):

| TLC | page/usage | in | feat | device instance id | reports declared |
|---|---|---|---|---|---|
| COL01 | `0001/0002` Mouse "HID-compliant mouse" | 8 | 65 | `HID\{00001124-...}_VID&0001004C_PID&0265&COL01\8&30C4FCAB&0&0000` | input `0x02`: buttons(1 bit, page 9 usage 1), X (page 1 usage 0x30, 8-bit rel −127..127), Y (usage 0x31, 8-bit rel); feature `0x55`: page FF02 usage 0x55, 64 bytes |
| COL02 | `FF00/0014` "HID-compliant vendor-defined device" | 3 | 0 | `HID\{00001124-...}_VID&0001004C_PID&0265&COL02\8&30C4FCAB&0&0001` | input `0x90`: battery level (page 0x85 usage 0x65) + 3 flags (usages 0x46, 0x44, 0x61) |

Parent: `BTHENUM\{00001124-0000-1000-8000-00805F9B34FB}_VID&0001004C_PID&0265\7&200747E8&0&187EB96A0F0A_C00000000`
("Bluetooth HID Device", inbox `hidbth`). `Get-PnpDevice -PresentOnly` for 0265: Bluetooth Device
Identification Service, COL01 Mouse, COL02 vendor-defined, parent HIDClass.

**E1a/E1b/E1c answers: no `FF00/0B` collection exists on Windows; the vendor collection the device
actually exposes is `FF00/0014` (3-byte report `0x90` only). Report `0x31` is not declared by any
collection and there is no `0xF1` feature report.** (The `FF00/0B` with report ids `0xE0/0x9A/0x90`
in RESEARCH §1.2 is macOS' virtual IOHIDResource interface, not a Windows-visible device TLC.)
`desc` could not dump the raw descriptor: `IOCTL_HID_GET_REPORT_DESCRIPTOR` (0x000B0007) returns
error 1 from user mode on both collections; the report-id lists above come from
`HidD_GetPreparsedData` + `HidP_GetCaps` / `HidP_GetValueCaps` / `HidP_GetButtonCaps`, which do
work on an access-0 handle.

## 3. E2 — raw touch stream: blocked in user mode by the HID stack

- `read --page FF00 --usage 14 --seconds 5/8` on COL02: 0 reports (idle pad sends nothing; the
  `0x90` battery report is not emitted unprompted).
- Mode switch: `HidD_SetFeature(h, {F1,02,01}, 3)` → FALSE, error 1 (`ERROR_INVALID_FUNCTION`),
  because COL02 has `FeatureReportByteLength = 0`. Raw
  `DeviceIoControl(IIOCTL_HID_SET_FEATURE = 0x000B0191, {F1,02,01}, 3)` → also error 1;
  `IOCTL_HID_GET_FEATURE(0xF1)` → error 1. The `0xF1` report is not declared in either TLC, and
  the mouse TLC (feature 0x55 declared, 65 bytes) cannot be opened rw because `mouhid` owns it
  exclusively (error 5).
- No 0x31 has ever arrived, and it cannot without a mode switch. It is also **not a declared
  report**: the Magic Trackpad 2 BT report descriptor has no `0x31`; Linux's `hid-magicmouse`
  registers it by hand (`hid_register_report(hdev, HID_INPUT_REPORT, TRACKPAD2_BT_REPORT_ID, 0)`)
  and its `report_fixup` stories confirm the descriptor does not carry it; the Linux userspace
  project `philpax/magic-trackpad-2-linux-userspace` states the same and has to patch the SDP
  HID record with an added vendor collection declaring report `0x31` (147 bytes) to get it via
  hidraw. On Windows hidclass only delivers reports whose report id is in the parsed descriptor
  (unknown ids are dropped). The reference driver `vitoplantamura/MagicTrackpad2ForWindows` is a
  **kernel filter** below hidclass that sends the `F1 02 01` feature report and reads/re-parses raw
  reports itself (its issue #68 describes the BT bring-up: the pad streams 9-byte mouse-mode
  reports, then 0x31 multitouch reports after the F1 SET_REPORT is acknowledged).

**Consequence: TODO §2/§5 Stage-1 (user-mode ReadFile on a vendor collection) cannot be built as
written on this OS with the inbox stack.** A kernel component (or a descriptor/SDP patch) is
required to (a) send `F1 02 01` as a raw feature report and (b) receive `0x31`. See §6.

## 4. E3 — suppression test (disable the mouse TLC devnode)

Elevated `Disable-PnpDevice -InstanceId 'HID\{00001124-...}_VID&0001004C_PID&0265&COL01\8&30C4FCAB&0&0000' -Confirm:$false`:

- COL01 → `status=Error, problem=CM_PROB_DISABLED` (devnode stopped, Mouse class).
- COL02 vendor TLC stayed `OK`, the parent `Bluetooth HID Device` stayed `OK`, and COL02 could
  still be opened and read from (product string "Magic Trackpad" still readable) for the whole
  disabled period → disabling the mouse collection does **not** tear down the device or the
  vendor collection, and the device stays connected.
- `Enable-PnpDevice` on the same instance restored COL01 to `OK` (mouse TLC present again).
- Not answerable yet: "cursor frozen while frames keep flowing" (by design of the test) —
  frames cannot arrive in user mode at all (E2); cursor-freeze by hand was not needed since the
  mouse TLC devnode itself was stopped. Re-apply behaviour after a BT power-cycle/re-pair was
  not tested (needs the pad's power switch / a BT radio restart); the disabled state did not
  survive the `Enable-PnpDevice` we ran.

## 5. Environment snapshot (E5 inputs, recorded; `inject` not run yet)

- `HKCU\Control Panel\Mouse`: `MouseThreshold1=6`, `MouseThreshold2=10`, `MouseSpeed=1`,
  `MouseSensitivity=10` → **Enhance pointer precision ON**, acceleration active. Settings →
  Mouse shows the box ticked. Engine must set 0/0/0 + speed 10 while it runs and restore 6/10/1.
- Display: single Radeon output 4096×2304, `AppliedDPI=192` (200 % scaling) — injected counts are
  scaled by the system; a 1:1 pixel check needs 100 % or an account of the 2× factor.
- Secure Boot: `HKLM\SYSTEM\CurrentControlSet\Control\SecureBoot\State` absent → legacy BIOS
  boot, no UEFI Secure Boot → test-signing a KMDF driver is not blocked (E7 still to run:
  `bcdedit /set testsigning on`, check `bcdedit /enum {current}`).
- Paired BT: Magic Trackpad 2 (18:7E:B9:6A:0F:0A, PID 0265) and Ted's Magic Keyboard (PID 0267).

## 6. What this means for the plan (decision needed)

Stage 1 as specified (pure user mode) is blocked by two independent facts: the `0xF1 02 01` mode
switch cannot be sent through hidclass (undeclared feature report), and `0x31` is not a declared
input report so hidclass will not deliver it. Options, in order of effort:

1. **Minimal KMDF HID lower filter** (the Stage-2 architecture of RESEARCH §4.2 option 2, now on
   the critical path): hook `IOCTL_HID_GET_REPORT_DESCRIPTOR` to present a descriptor that adds a
   vendor TLC declaring input report `0x31` (max 139 bytes) and feature report `0xF1` (3 bytes),
   send `F1 02 01` once at start (raw request below hidclass), and (optionally) drop/disable the
   mouse TLC's reports for suppression. Then the existing user-mode plan works unchanged:
   `ReadFile` the added collection, `HidD_SetFeature` for the mode switch, `SendInput` for
   output. Test-signing is available (no Secure Boot). Reference code: `AmtPtpHidFilter` in
   imbushuo/vitoplantamura (MIT-style).
2. Fork `vitoplantamura/MagicTrackpad2ForWindows`'s filter (already signed for Win10/Win11) and
   attach the macOS-feel user-mode engine to it (it exposes PTP, not raw 0x31, so its filter
   would need to forward raw reports too).
3. Hack: patch the cached Bluetooth HID SDP record / descriptor like the Linux userspace project
   does (no Windows precedent known; fragile, not recommended).


## 7. The kernel piece: `mactouchpump.sys` (windows/driver/)

**Working position: a KMDF 1.15 lower filter on the COL01 collection devnode**
(`HID\{00001124-0000-1000-8000-00805f9b34fb}_VID&0001004c_PID&0265&Col01\8&30c4fcab&0&0000`,
class Mouse — below mouhid, above the collection PDO), installed by INF
(`mactouchpump.inf`, Include=msmouse.inf / Needs=HID_Mouse_Inst.NT*, `LowerFilters` AddReg,
service + binary named `mactouchpump2`; bump DriverVer for PnP to reconfigure the devnode).
The earlier BTHENUM lower-filter position was disproved by the driver's own counters: it only
ever saw the Bluetooth-side ioctl `0x410003`, never HID ioctls and never a 0x31 report
(hidclass's child-collection machinery lives inside hidbth).

What the filter does (proven: all 0x31 frames reach user mode):

* **Detour** (after imbushuo/vitoplantamura `Detour.c`): from SelfManagedIoInit it walks
  `IoGetLowerDeviceObject(WdmDeviceObject)` -> transport driver object ->
  `DriverExtension->IoClientExtension` (checked: first 4 bytes == "HIDC") ->
  `IRP_MJ_INTERNAL_DEVICE_CONTROL` of the transport driver object is replaced by the handler
  saved in the HID class extension (`hidTransportClassExtension = (PHIDCLASS_DRIVER_EXTENSION)
  (IoClientExtension+1)`). With that, direct `IOCTL_HID_READ_REPORT` /
  `IOCTL_HID_SET_FEATURE` requests the filter builds itself reach hidbth's minidriver instead
  of being swallowed by hidclass's regular class dispatch. Diagnostics: DetourResult, old ->
  new dispatch (observed e.g. 0x611924C0 -> 0x4B8D5B20).
* **Mode switch**: `IOCTL_HID_SET_FEATURE` F1 02 01 via a HID_XFER_PACKET in
  `WdfRequestWdmGetIrp(req)->UserBuffer`; retried on a 2 s timer until NT_SUCCESS
  (LastModeSwitchStatus = 0, ModeSwitched = 1 at the first attempt).
* **Read pump**: its own `IOCTL_HID_READ_REPORT` loop against `WdfDeviceGetIoTarget(Device)`
  (one request outstanding, re-issued from the completion routine via a work item); frames
  with `reportId == 0x31` and `(len-4) % 9 == 0` are copied with their true length into a
  manual queue; everything else is re-read.
* **Pass-through**: every request arriving on the filter's default queue (`PowerManaged =
  WdfFalse`, parallel) is forwarded to the default target with
  `WdfRequestFormatRequestUsingCurrentType` + `WdfRequestSend(..., SEND_AND_FORGET)`. (A
  plain `WDF_NO_SEND_OPTIONS` send with no completion routine is refused by WDF itself:
  WdfRequestSend returned FALSE, status 0xC0000010; that was what kept the devnode in
  CM_PROB_FAILED_START.) After the fix the devnode starts cleanly: OK, FwdCount grows,
  FwdFailCount 0.
* **User-mode side**: control device `\Device\mactouchpump2` (symlink
  `\DosDevices\mactouchpump2`, NT path `\??\mactouchpump2`; the win32 `\\.\` form did not
  resolve from an unelevated client — open with NtCreateFile). Two IOCTLs on the control
  device: `IOCTL_MACTOUCH_GET_STATE` 0x222000 -> MACTOUCH_DIAG counters;
  `IOCTL_MACTOUCH_READ_FRAME` 0x222004 -> the request is parked in the manual queue and
  completed with the next frame's bytes (blocking DeviceIoControl per frame). IRP_MJ_READ on
  the control device was abandoned: WDF never dispatched it to the EvtIoRead handler (client
  got STATUS_INVALID_PARAMETER 0xC000000D).
* **Counters** also mirrored to `HKLM\SYSTEM\CurrentControlSet\Services\mactouchpump2\Dnn`:
  D09 LowerTarget!=NULL, D10 WdmDeviceObject, D11 DetourResult, D12 client id, D13 old /
  D14 new dispatch, D20 CntInternal, D21 ConfigureAttempts, D22 CntDelivered, D23 CntDropped,
  D24 CntDefault, D25 CntDeviceControl, D26 IoctlCount, D27 LastModeSwitchStatus,
  D28 DetourResult, D29 ModeSwitched, D30 LowerTarget!=NULL, D31..46 IoctlLog[16],
  D50 FwdCount, D51 FwdFailCount, D52 FwdLastStatus, D53 TransportSent, D54 TransportDone,
  D55 TransportFailed, D56 TransportNonTouch, D57 TransportOutstanding, D58 ClientIdFirst4,
  D59 OldDispatchLow, D60 NewDispatchLow.

Build/deploy: `windows/driver/build.bat` (MSVC Build Tools + WDK 10.0.26100, KMDF 1.15,
direct cl/link); `sign.ps1` (self-signed cert `CN=mactouch test signing`, inf2cat, signtool);
`deploy4.ps1` (bump DriverVer -> sign -> pnputil /add-driver /install -> restart devnode).
Replacing a package bound to a running devnode hits "service marked for deletion" (1072)
until a reboot; prefer the in-place update (new DriverVer, add-driver, restart) or stage the
new package in the store and boot. In-place updates only take effect after a reboot when
pnputil reports "System reboot is needed to complete install operations".

## 8. First real capture: windows/capture1.jsonl (2521 frames, 46 s of random gestures)

All frames 0x31, all lengths 4 + 9N (13 / 22 / 31 -> 1 / 2 / 3 touches; 1808 / 707 / 6
frames), zero decode invariant violations (x within [-3678, 3934], y within [-2586, 2479],
lengths consistent), mean interval 18.3 ms. Decoded exactly as `analysis/tp2.py` does; the
reader's parse equals `decode_touch` (id, st, x, y, major, minor, size, press, orient).

Touch state values observed, completing the "TO VERIFY" item of MAPPING.md §1:
0x80 touching (2867 records), 0xC0 lift/end (111, press/size ~0), plus 0x40 (107) and 0x00
(155). A new contact shows the sequence 0x00 -> 0x40 -> 0x80 -> ... -> 0xC0 -> 0x00 -> gone:
the leading 0x00/0x40 records of a finger carry real size/pressure (e.g. press 171, size 45
on the 0x00 and 0x40 records, 165 on the 0x80 after), so "0x40/0x00 = not touching" only
holds for the trailing zeroed records (post-lift). Active test should stay `state == 0x80`
(consistent with Linux down = 0x80); leading 0x00/0x40 records are pre-contact.
Clicks nibble (b1 & 0x0F) observed values: 0, 1, 8, 9. Bit 0 = physical button; bit 3
toggles frame to frame even while the button is held (9 <-> 1) — meaning unknown (possibly a
device flag/timestamp bit); do not treat bits 1-3 as buttons yet. Raw timestamps (b1 bits
6-7, b2, b3) are not in the capture jsonl — add raw hex to the reader output when they
matter.

## 9. The C++ recognizer port (windows/mactouch_recognizer.*) — passing

`mactouch_config.h` (DEFAULTS of analysis/recognizer.py, all doubles), `mactouch_recognizer.h`
/ `.cpp` (platform-free Recognizer: feed_frame / tick / ops / run_frames; CPython's
`math.hypot` vector_norm ported for 2 args so the doubles match; std::set iteration = ascending
ids like the Python small-int sets), `mactouch_recognizer_test.cpp`
(`selftest <frames.tsv> <expected.csv>`), `build_recognizer_test.bat`.

Result 2026-12-19 (MSVC 19.44, x64): all four pairs pass with 0 mismatches, 0 missing —
synth-vectors (2009 frames, 14 scenarios), guided-20261217-164451 (5886, 14),
guided-ambiguous-20261218-150756 (7660, 15), windows-20261219 (665, 1).

Replay precision fix: the exported frames.tsv could not reproduce expected.csv even with the
Python reference (guided drag2_right was off by 1-2 units: %.3f ms and %.4f mm rounding).
analysis/export_replay.py now writes t_ms with 6 decimals (ns) and x_mm/y_mm as %.17g
(round-trip doubles); the expected.csv files are byte-identical to before, and the tsv -> CSV
round trip is now exact for every scenario in Python and in the C++ selftest.

## 10. Engine polish (2026-12-19/20)

- Y sign in the live decoder: Linux hid-magicmouse negates the raw Y (its ABS_MT_POSITION_Y
  is down-positive; raw device Y is inverted vs pointer motion). tp2.y is therefore
  down-positive, while the recognizer's y_mm is up-positive (macOS convention). The engine and
  verify canvas convert with y_mm = (-c.y - Y_MIN)/Y_UPMM; first live test had vertical motion
  inverted because of this.
- SPI_SETMOUSESPEED takes the speed as the VALUE in pvParam (uiParam 0); calling it with the
  speed in uiParam returns FALSE silently. SPIF_UPDATEINIFILE makes the change visible in
  HKCU\Control Panel\Mouse (used to verify neutralise/restore).
- Pointer gain is scaled by screen / 2048x1152 (the Mac display the table was fitted on),
  per axis, after SetProcessDPIAware(); 1920x1080 -> 0.9375 ("slightly too fast" fixed).
- Right-click stagger: right_click_delay_ms = 200 (placeholder until measured on macOS):
  a click pressed with ONE finger that landed within the delay is deferred; a second finger
  landing before t_land + delay -> RDOWN; otherwise LDOWN (at deadline or at release).
  Python reference updated (test_recognizer: 33 extra cases pass; click1's synthetic press
  lands 100 ms after the finger, so its deferred LDown shows a shorter hold); replay expected
  CSVs unchanged; C++ port re-verified on all four replay pairs + a synthetic click-delay set.
- Frame timing observed in live logs: pad reports arrive every 11.25 ms median (89 Hz), Move
  ops on 75% of frames, median inter-op 11.26 ms; the device's 12-bit timestamp shows ~28% of
  reports missed (delta 2, likely the pump re-arm gap). Slow sub-1-px motion quantises to
  1 px steps every ~22 ms median.
- Freeze when Task Manager is in front: UIPI blocks SendInput from a medium-integrity process
  while the foreground window is elevated; alt-tab restored it. Fix: the logon task runs the
  engine with RunLevel Highest (same user/session, elevated token). So `mactouch.exe stop`
  from a normal shell can still signal an elevated engine, the stop event
  (`mactouch_stop_event`) is relabelled Medium integrity (SDDL "S:(ML;;NW;;;ME)").
