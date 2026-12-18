#!/bin/bash
# run_guided.sh — guided gesture capture on macOS: record -> analyze -> fit
# Usage: ./run_guided.sh            (interactive; press Enter after each step)
#        ./run_guided.sh --duration 60   (optional extra args passed to mactouch-capture)
set -uo pipefail
cd "$(dirname "$0")"
mkdir -p data/sessions
OUT="data/sessions/guided-$(date +%Y%m%d-%H%M%S).jsonl"
echo "capture -> $OUT"
./capture/mactouch-capture --guide --out "$OUT" --label guided-session "$@"
echo
echo "==== capture saved: $OUT"
echo "==== analyze_capture.py"
python3 analysis/analyze_capture.py "$OUT" | tee data/sessions/last-analysis.txt
echo
echo "==== fit_macos_gains.py"
python3 analysis/fit_macos_gains.py "$OUT" | tee data/sessions/last-fit.md
