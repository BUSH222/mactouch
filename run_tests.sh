#!/bin/bash
# run_tests.sh — all checks that do not need hands on the pad or Windows
set -uo pipefail
cd "$(dirname "$0")"
fail=0
echo "== validate_synth.py (encoder -> hex -> python decoder vs LABELS)"; python3 analysis/validate_synth.py | tail -1 || fail=1
echo "== test_recognizer.py (state machine vs expected ops)";        python3 analysis/test_recognizer.py | tail -1 || fail=1
echo "== test_cpp_decoder.py (C++ decoder vs vectors.txt)";          python3 analysis/test_cpp_decoder.py || fail=1
echo "== python syntax"; python3 -m py_compile analysis/*.py && echo "py_compile OK" || fail=1
exit $fail
