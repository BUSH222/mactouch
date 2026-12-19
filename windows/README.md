# windows/ - step-2 starter kit and the working Windows implementation

**Install:** run `powershell -ExecutionPolicy Bypass -File windows\setup.ps1` (elevated; one
shot: test signing, cert, Boot Camp driver removal, build, sign, filter install, logon task).
Full instructions: the root `README.md` ("Installation"); filter internals: `driver/README.md`;
measured findings: `findings.md`.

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

## Status on the real machine (Tiny10, 2026-12-19)

The starter kit above is historical. What exists and works now — see `findings.md` §7–§8 for
details: the kernel filter in `driver/` (KMDF lower filter on the COL01 collection devnode,
detour + F1 mode switch + own `IOCTL_HID_READ_REPORT` pump; control device
`\Device\mactouchpump2`; test-signed, test-signing on), `pump_reader.py` (user-mode reader,
blocking `IOCTL_MACTOUCH_READ_FRAME` 0x222004, `--diag` for the driver counters) and
`capture_to_session.py`.

Capture + convert loop (replaces the starter-kit experiments):

```
:: gestures capture, one JSON frame per line with raw hex and timestamps
python windows\pump_reader.py --seconds 45 --out windows\captureN.jsonl
:: to the macOS session jsonl shape (meta/hid/mt/ev/note records, analysis/tp2.py decode)
python windows\capture_to_session.py windows\captureN.jsonl -o windows\sessionN.jsonl --id winA
:: offline replay + reference recognizer on the real Windows capture
python analysis\export_replay.py windows\sessionN.jsonl --out-dir windows\replay
```

Frame lines: `t` (s from start), `t_ns` (monotonic ns from start), `wall_ns` (Unix epoch ns
at receipt), `raw` (hex), `ok`, `len`, `clicks` (b1 & 0x0F), `n`, `touches[]` (same fields as
`analysis/tp2.py` `decode_touch`). In the session output `st` maps 0x80→3 (first frame)/4, 0xC0→5,
0x40→2, 0x00→1; `z` = press/256, `size` = size/256, `maj`/`min` are raw bytes (not mm).

## The recognizer port (C++17, TODO.md §4) — done, passing

- `mactouch_config.h` — the fitted constants (`DEFAULTS` of `analysis/recognizer.py`).
- `mactouch_recognizer.h` / `.cpp` — platform-free `Recognizer` (feed_frame / tick / ops /
  run_frames), statement-for-statement port of the Python reference; `hypot` is CPython's
  `math.hypot` algorithm so the doubles match.
- `mactouch_recognizer_test.cpp` — `selftest <frames.tsv> <expected.csv>`: per scenario a
  fresh recognizer, totals `dx,dy,nmove,npress,nvscroll,vsum,nhscroll,hsum`, exit 0 iff all
  match. Build: `build_recognizer_test.bat` (cl /O2 /std:c++17).

```
mactouch_recognizer_test.exe selftest replay\synth-vectors.frames.tsv                     replay\synth-vectors.expected.csv
mactouch_recognizer_test.exe selftest replay\guided-20261217-164451.frames.tsv           replay\guided-20261217-164451.expected.csv
mactouch_recognizer_test.exe selftest replay\guided-ambiguous-20261218-150756.frames.tsv replay\guided-ambiguous-20261218-150756.expected.csv
mactouch_recognizer_test.exe selftest replay\windows-20261219.frames.tsv                 replay\windows-20261219.expected.csv
:: all four: mismatches: 0, missing: 0 -> OK
```

(Replay tsv precision was fixed on 2026-12-19: `export_replay.py` now writes t_ms at ns and
coordinates at `%.17g`, so parsing a tsv reproduces expected.csv for every scenario.)


## Engine and verify tool notes (2026-12-19/20)

- `mactouch.exe` (build: `build_mactouch.bat`; sources `mactouch.cpp`, `mactouch_recognizer.*`,
  `mactouch_config.h`): `run` reads frames from `\\.\mactouchpump2`, neutralises Windows
  pointer acceleration (`SPI_GETMOUSE` saved to `%LOCALAPPDATA%\mactouch\state.txt`, set to
  0/0/0 speed 10, restored on exit / by `mactouch stop`, which also signals a running engine
  via the `mactouch_stop_event`), feeds the recognizer and emits with SendInput (moves, L/R
  buttons, WHEEL/HWHEEL). `replay <frames.tsv>` drives the same emitter from a recording
  (`--speed`, `--dry`), `selftest` spawns `mactouch_recognizer_test.exe`.
- **Resolution-scaled pointer gain**: the gain table was fitted on a 2048x1152 display, so
  the emitter scales Move deltas by `screen_width/2048` (x) and `screen_height/1152` (y),
  physical pixels (`SetProcessDPIAware`); `--gain <x>` multiplies on top. On 1920x1080 that is
  0.9375. The verify canvas applies the same scale.
- **Right-click stagger** (`right_click_delay_ms = 200` in `mactouch_config.h` and
  `analysis/recognizer.py` DEFAULTS): a click pressed with one finger that landed within the
  delay is held back — a second finger landing before `t_land + delay` gives RDOWN, otherwise
  it resolves to LDOWN (at the deadline or at release). Placeholder value, to be measured on
  macOS.
- `mactouch_verify.exe` (build: `build_mactouch_verify.bat`; `mactouch_verify.cpp`): the
  Windows counterpart of `verify/mactouch-verify` — fullscreen black canvas with the
  recognizer's predicted dot (white / yellow = left held / red = right held) vs the real
  cursor, HUD (err now, last resync, resyncs, gain scale + resolution factors, buttons,
  target, status/frames/dt). Keys: space resync, c hide/show cursor, q target (hit/miss),
  [ / ] gain scale, esc quit.
