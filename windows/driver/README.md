# windows/driver/ — mactouchpump.sys

A small KMDF lower filter for the Magic Trackpad 2 over Bluetooth (`VID_004C / PID_0265`) that
makes the raw `0x31` touch frames reachable from user mode. It is the missing piece found by
the E1/E2 survey (see `../findings.md`): inbox `hidbth`/`hidclass` enumerate the pad in its
default mouse mode, whose report descriptor declares only report `0x02` (mouse) and `0x90`
(vendor status FF00/0014) and no `0x31` / feature `0xF1`.

## Where it sits and what it does

Installed as a `LowerFilters` entry on the trackpad's Bluetooth HID devnode
(`BTHENUM\{00001124-...}_VID&0001004c_PID&0265`), i.e. **below** `hidclass` and above the
`hidbth` minidriver, the same place Boot Camp's `appletpp.sys` lived. In that position all of
`hidclass`'s HID internal ioctls to the minidriver pass through the filter.

1. At device start (`EvtDeviceSelfManagedIoInit`, again on restart) it sends the feature report
   `F1 02 01` to the minidriver as an `IOCTL_HID_SET_FEATURE` with a `HID_XFER_PACKET` in
   `Irp->UserBuffer` (the hidclass→minidriver protocol). The pad acknowledges it and switches
   from mouse mode to multitouch mode, after which it streams `0x31` reports. If the send fails
   it is retried every 2 s (`EvtDeviceD0Exit` stops the timer).
2. Every `IOCTL_HID_READ_REPORT` hidclass issues is forwarded unchanged with a completion
   routine. On completion, if the report starts with `0x31` and has the 4-byte header plus a
   whole number of 9-byte touch records, the raw report — **as delivered, with its actual
   length** — is copied to the oldest pending user-mode `ReadFile` on the filter's own device
   interface and the memset/user read is completed. No reader waiting → the frame is dropped.
   The request is then completed upward untouched, so hidclass behaves exactly as without the
   filter (it ignores undeclared report ids).
3. Everything else (`IOCTL_HID_GET_REPORT_DESCRIPTOR`, `GET/SET_FEATURE`, strings, attributes,
   ...) is passed through unmodified by `EvtIoInternalDeviceControl` / `EvtIoDeviceControl`
   with `WdfRequestFormatRequestUsingCurrentType`.

No report-descriptor rewriting, no PTP emulation, no hidclass patching: hidclass still owns the
collections (COL01 mouse, COL02 vendor). Suppression falls out of the mode switch: once the pad
is in multitouch mode it stops sending mouse reports, so the cursor no longer moves from the
pad (if mouse reports do continue in multitouch mode the fallback is the already-verified
`Disable-PnpDevice` on the COL01 devnode, see `../findings.md` §4).

Device interface for user mode (the only new interface):

    GUID {e4c1b6a2-7d0e-4f3b-9a51-2c8e6f0d7b11}

Open the interface with `CreateFile`, then blocking `ReadFile` returns one raw report per call.
Frame layout is the same as on the wire and in `MAPPING.md` §1:
`[0x31][b1][b2][b3]` + N × 9-byte touch records; the number of touches is `(length - 4) / 9`.

## Files

- `mactouchpump.c` — the driver (single file, KMDF 1.15).
- `mactouchpump.inf` — installs the filter on the BT HID devnode (`Include=hidbth.inf`,
  `Needs=HIDBTH_Inst.NT*`, `LowerFilters=mactouchpump`, `KmdfLibraryVersion=1.15`).
- `build.bat` — compiles and links with MSVC Build Tools + WDK 10.0.26100 (cl + link, no VS IDE /
  platform toolset needed; KMDF 1.15 headers/libs so it loads on Windows 10 19041+).
- `sign.ps1` (elevated) — creates the self-signed code-signing cert `CN=mactouch test signing`
  if absent (LocalMachine\My, trust added to LocalMachine\Root + TrustedPublisher), runs
  `inf2cat /os:10_X64`, signs `mactouchpump.sys` and `mactouchpump.cat` with SHA-256, then
  `bcdedit /set testsigning on`. Requires a reboot for test-signing to take effect.
- `install.ps1` (elevated) — `pnputil /add-driver mactouchpump.inf /install`, then disables and
  re-enables the BT HID devnode so the filter binds; logs to `install.log`.
- `schedule_install.ps1` (elevated) — registers a one-shot SYSTEM scheduled task
  `mactouch-install-once` that runs `install.ps1` 25 s after the next boot (so the install does
  not need a UAC prompt after the test-signing reboot). Delete it afterwards with
  `Unregister-ScheduledTask -TaskName mactouch-install-once`.
- `../pump_reader.py` — user-mode reader/decoder used to verify the pipeline.

## Build / sign / install / verify

    build.bat                                  (plain cmd; creates mactouchpump.sys)
    powershell -File sign.ps1                  (elevated; reboot afterwards)
    powershell -File install.ps1               (elevated; after the reboot)
    python ..\pump_reader.py --seconds 20      (touch the pad while it runs)

## Uninstall

    pnputil /enum-drivers | findstr /i mactouchpump     (find the oemNN.inf)
    pnputil /delete-driver oemNN.inf /uninstall /force  (elevated)
    bcdedit /set testsigning off                        (elevated; reboot to clear Test Mode)
