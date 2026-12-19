# windows/driver/ — the kernel filter `mactouchpump2`

A minimal KMDF 1.15 lower filter driver for the Magic Trackpad 2 (Bluetooth, VID_004C /
PID_0265) on Windows 10 x64. It is what makes the raw multitouch stream reach user mode on
Windows with the inbox Bluetooth HID stack (see `../findings.md` §7 for the full story).

## Where it sits

A **lower filter on the trackpad's HID mouse-collection devnode** (class Mouse):

    HID\{00001124-0000-1000-8000-00805f9b34fb}_VID&0001004c_PID&0265&Col01\8&30c4fcab&0&0000

stack: hidclass collection PDO → [ our filter ] → mouhid (FDO) → mouclass. The INF
(`mactouchpump.inf`) installs it with `Include=msmouse.inf / Needs=HID_Mouse_Inst.NT*` and
adds `LowerFilters = mactouchpump2`; service + binary are named **mactouchpump2**
(`ServiceBinary = %12%\mactouchpump2.sys`).

(The earlier idea — a lower filter on the BTHENUM devnode — was abandoned: there the driver
only ever sees Bluetooth-side ioctls, never HID ones.)

## What it does

* **Detour** (after imbushuo/vitoplantamura `Detour.c`, run from `SelfManagedIoInit`):
  `IoGetLowerDeviceObject` → transport driver object → `DriverExtension->IoClientExtension`
  (must start with "HIDC") → replaces the transport driver object's
  `IRP_MJ_INTERNAL_DEVICE_CONTROL` handler with the one saved in the HID class extension
  (`(PHIDCLASS_DRIVER_EXTENSION)(IoClientExtension + 1)`). This lets the filter send its own
  `IOCTL_HID_READ_REPORT` / `IOCTL_HID_SET_FEATURE` requests down to hidbth's minidriver
  instead of having hidclass swallow them.
* **Mode switch**: sends feature report `F1 02 01` (`IOCTL_HID_SET_FEATURE`, HID_XFER_PACKET in
  the IRP's UserBuffer), retried every 2 s until acknowledged. In multitouch mode the pad
  sends `0x31` frames only, so the inbox mouse collection gets nothing — the cursor no longer
  moves by itself (suppression is inherent, no PnP disable needed).
* **Read pump**: one outstanding `IOCTL_HID_READ_REPORT` on the default target, re-issued from
  the completion routine via a work item; reports with `reportId == 0x31` and
  `(len - 4) % 9 == 0` are copied with their true length into a manual queue.
* **Pass-through**: requests arriving on the filter's default queue are forwarded to the
  default target with `WdfRequestFormatRequestUsingCurrentType` +
  `WdfRequestSend(..., WDF_REQUEST_SEND_OPTION_SEND_AND_FORGET)`. (A plain send without a
  completion routine is refused by WDF itself — `WdfRequestSend` returned FALSE,
  `STATUS_INVALID_DEVICE_REQUEST`.)

## Control device (user-mode side)

`\Device\mactouchpump2`, symlink `\DosDevices\mactouchpump2` (NT path `\??\mactouchpump2`;
the Win32 `\\.\` name does not resolve for an unelevated client — open with `NtCreateFile`, as
`../mactouch.cpp` and `../pump_reader.py` do).

| IOCTL | code | meaning |
|---|---|---|
| `IOCTL_MACTOUCH_GET_STATE` | `0x222000` | fills a `LONG[37]` diag struct (see below) |
| `IOCTL_MACTOUCH_READ_FRAME` | `0x222004` | blocks until the next `0x31` frame; output buffer = report bytes (≥ 8 bytes), `Returned = len` |

Diag struct order (LONGs): ModeSwitched, ConfigureAttempts, LastModeSwitchStatus, CntInternal,
CntDelivered, CntDropped, CntDefault, CntDeviceControl, IoctlCount, IoctlLog[16],
DetourResult, FwdCount, FwdFailCount, FwdLastStatus, TransportSent, TransportDone,
TransportFailed, TransportNonTouch, TransportOutstanding, ClientIdFirst4, OldDispatchLow,
NewDispatchLow, ForwardSendOk, TransportLastStatus, CntRead, ReadFwdStatus. The same counters
are mirrored to `HKLM\SYSTEM\CurrentControlSet\Services\mactouchpump2\Dnn` (D09 LowerTarget,
D10 WdmDeviceObject, D11/D28 DetourResult, D12 client id "HIDC", D13 old / D14 new dispatch,
D20..D30 queue counters, D31..D46 IoctlLog, D50..D60 forwarding/transport counters).

## Build / install

* Build: `build.bat` (needs MSVC Build Tools 2022 + WDK 10.0.26100; compiles with `cl /kernel`,
  links with `link /DRIVER`, KMDF 1.15 — no VS WDK platform toolset needed).
* Sign: Inf2Cat (`/os:10_X64`) + signtool with the self-signed cert `CN=mactouch test signing`
  (test signing must be on: `bcdedit /set testsigning on`, reboot; Secure Boot off).
* Install: `powershell -ExecutionPolicy Bypass -File ..\setup.ps1` — the one-shot installer
  (cert, bootcamp-driver removal, build, sign, `pnputil /add-driver mactouchpump.inf /install`,
  devnode binding, logon task). See the root `README.md` for the full instructions and manual
  steps.

## Notes / pitfalls learned

* Renaming: an old `mactouchpump` service/package (previous attempt) left "marked for
  deletion" entries (error 1072 on add-driver / sc create) until a reboot; that is why the
  final names carry the `2`.
* PnP only re-reads the LowerFilters list from an INF install (a manual registry value under
  the devnode's `Device Parameters` showed up as `DEVPKEY_Device_LowerFilters` but was not
  honoured) and only picks up a changed INF package when `DriverVer` is bumped.
* Replacing a package that is currently bound to a running devnode: `pnputil /delete-driver
  /uninstall /force` then `/add-driver /install` — the install may defer to the next boot
  ("pending system reboot").
* `IRP_MJ_READ` on the control device never reached the queue handler (WDF answered
  `STATUS_INVALID_PARAMETER`), hence the blocking `IOCTL_MACTOUCH_READ_FRAME` design.
