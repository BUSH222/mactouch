# windows/replay/ — offline replay data for the C++ recognizer port

Exported from the Mac by `analysis/export_replay.py` (sessions) and from `verify/selftest_frames.txt`
(vector corpus). Used by `mactouch_recognizer_test.exe selftest <frames.tsv> <expected.csv>` to
verify that the Windows port of `analysis/recognizer.py` (model v3) reproduces the Python
reference exactly — no device and no admin rights needed.

## Frames file (`*.frames.tsv`)

```
<scenario> <TAB> <t_ms> <TAB> <click 0|1> <TAB> id,x_mm,y_mm;id,x_mm,y_mm;...
```

- `scenario` — guide step id (session files) or vector name (`synth-vectors`); **a change of
  scenario starts a fresh recognizer** (and resets nothing else).
- `t_ms` — frame timestamp in ms (dt is derived from it; `t_ns = llround(t_ms * 1e6)`).
  **Precision (2026-12-19):** `t_ms` is written with 6 decimals (ns) and the coordinates as
  shortest round-trip doubles (`%.17g`) since the earlier `%.3f` / `%.4f` rounding made the
  reference itself disagree with its own expected.csv on `drag2_right` (1-2 units).
  With the lossless export, re-parsing a frames.tsv reproduces expected.csv exactly for
  every scenario (Python AND C++). Regenerate with `analysis/export_replay.py <session> --out-dir windows/replay`.
- `click` — physical button state in that frame (the recognizer takes the edges).
- touch list — `pathIndex` (stable tracking id), x and y in mm on the pad (normalised × 160 × 114.9),
  `;`-separated; empty field = no fingers down.

## Expected file (`*.expected.csv`)

`scenario,dx,dy,nmove,npress,nvscroll,vsum,nhscroll,hsum`

- `dx, dy` — sum of all `Move` deltas (dx = sum of op.dx, dy = sum of op.dy);
- `nmove` — number of `Move` ops with non-zero delta;
- `npress` — count of `LDown` + `RDown`;
- `nvscroll, vsum` — count and sum of `d` of `VScroll` ops;
- `nhscroll, hsum` — same for `HScroll`.

Produced per scenario with `recognizer.run_frames(frames)` (momentum ticks included).

## Files

| file | frames | scenarios | source |
|---|---|---|---|
| `synth-vectors.frames.tsv` / `.expected.csv` | 2009 | 14 | `verify/selftest_frames.txt` (the 14 scripted vectors) |
| `guided-20261217-164451.frames.tsv` / `.expected.csv` | 5886 | 14 | session 1 (`data/sessions/guided-20261217-164451.jsonl`) |
| `guided-ambiguous-20261218-150756.frames.tsv` / `.expected.csv` | 7660 | 15 | session 2 (`data/sessions/guided-ambiguous-20261218-150756.jsonl`) |
| `windows-20261219.frames.tsv` / `.expected.csv` | 665 | 1 | first real Windows capture (`windows/capture2.jsonl` -> `windows/windows-20261219.jsonl` via `windows/capture_to_session.py`; random one/two-finger moves + scroll + click, scenario `win-basic`) |

Regenerate on the Mac: `python3 analysis/export_replay.py data/sessions/<capture>.jsonl`

Note: the guided-session CSV covers whole steps including the user's retries (e.g. `drag2_right`
mixes scroll attempts and the click-drag attempt, `click2` includes mayBegin/cancel scroll
pairs), so individual numbers there are not all "ideal gesture" outputs — the test is about
reproducing the reference op stream exactly.
