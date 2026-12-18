#!/bin/bash
# run_guided_ambiguous.sh — guided capture for the ambiguous finger-ownership cases (2026-12-17).
# Captures the MultitouchSupport contact stream, the real CGEvent cursor stream (ev: move / drag /
# scroll / clicks with x,y) and the raw HID reports in one file while stepping through the
# scripted gestures, then prints the per-phase analysis (which finger the cursor followed, jumps).
#
# Usage: ./run_guided_ambiguous.sh
#        ./run_guided_ambiguous.sh --duration 400    (extra args passed to mactouch-capture)
set -uo pipefail
cd "$(dirname "$0")"
mkdir -p data/sessions
OUT="data/sessions/guided-ambiguous-$(date +%Y%m%d-%H%M%S).jsonl"
echo "capture -> $OUT"
./capture/mactouch-capture --guide-ambiguous --out "$OUT" --label guided-ambiguous "$@"
echo
echo "==== capture saved: $OUT"
echo "==== analyze_ambiguous.py"
python3 analysis/analyze_ambiguous.py "$OUT" | tee data/sessions/last-ambiguous.txt
