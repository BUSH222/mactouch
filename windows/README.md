# windows/ — step-2 starter kit

**Start here: `../TODO.md`** — the full Windows playbook (toolchain on a clean Tiny10, probing,
suppression test, the C++ recognizer port with the offline replay data in `replay/`, the live
engine plan and the verification checklist).

Nothing here has been compiled on Windows yet (it was written on the Mac in step 1). What *is*
verified: the decoder in `mactouch_probe.cpp` (the `decode_report` function, byte-exact copy of
`analysis/tp2.py`) was compiled on the host with a shim and run against `vectors.txt`
(2009 vectors, 0 mismatches; plus a hand-built `0xF7` double report and a ±4096 boundary
vector). The Win32 parts (setupapi/hid enumeration, overlapped `ReadFile` loop, `SendInput`)
are conventional but untested.

Files:

- `mactouch_probe.cpp` — single-file probe:
  - `probe` — list every HID top-level collection with VID/PID, usage page/usage, input and
    feature report lengths, product string, device-interface path and hardware id
  - `desc --vid 04C --pid 0265` — hex dump of the device's own report descriptor per collection
    (`IOCTL_HID_GET_REPORT_DESCRIPTOR`) — this is RESEARCH.md §5 item 1; the Mac cannot show it
  - `decode [vectors.txt]` — decoder conformance test (the same corpus the Python decoder passes)
  - `read --vid 04C --pid 0265 --page FF00 --usage 0B [--mode-switch] [--seconds N]` —
    overlapped read loop, decodes `0x31` frames and prints `t, clicks, click, n, per-touch
    fields`; `--mode-switch` first writes feature report `F1 02 01` (puts the pad in multitouch
    mode; see RESEARCH §1.2)
  - `inject [n]` — `SendInput` smoke test (n relative moves + a left click)
- `vectors.txt` — 2009 conformance vectors exported from `data/synth/` by
  `analysis/export_vectors.py`:
  `scenario<TAB>frame<TAB>hex<TAB>clicks<TAB>n<TAB>id,st,x,y,orient,size,press,maj,min[;...]`

Build (x64 Native Tools Command Prompt for VS / Build Tools):

```
cl /O2 /EHsc mactouch_probe.cpp /link setupapi.lib hid.lib user32.lib
:: or
clang-cl /O2 /EHsc mactouch_probe.cpp /link setupapi.lib hid.lib user32.lib
```

First runs on the Tiny10 machine (in this order — corresponds to RESEARCH.md §5):

1. `mactouch_probe.exe probe | findstr /i "004C 0265"` — which collections exist, what they
   are called, whether a vendor collection with page `FF00` / usage `0B` is there.
2. `mactouch_probe.exe desc --vid 04C --pid 0265` — save the output (this is the descriptor we
   never saw on the Mac); look for report id `31`.
3. `mactouch_probe.exe decode vectors.txt` — expect `vectors: 2009  mismatches: 0`.
4. With no Apple/imbushuo/vitoplantamura driver installed, touch the pad one finger:
   `mactouch_probe.exe read --vid 004C --pid 0265 --page FF00 --usage 0B --mode-switch --seconds 10`
   Compare the printed frames with `analysis/tp2.py` output of the same gestures; if nothing
   arrives without `--mode-switch` but arrives with it, the mode switch is required (expected).
   Then check whether the cursor also moved (inbox mouse collection): that is the double-input
   problem of RESEARCH §4.2.
5. `mactouch_probe.exe inject 30` — sanity check that injected motion moves the cursor under
   the current mouse settings (and note whether "Enhance pointer precision" is on).

Also see `../RESEARCH.md` §5 for the remaining experiments (disable the mouse TLC via
`DIF_PROPERTYCHANGE`/`DICS_DISABLE`, latency measurement with QPC timestamps, wheel smoothness
survey, Secure Boot/test-signing state).
