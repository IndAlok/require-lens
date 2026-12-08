#!/usr/bin/env bash
# Full pinned-interpreter acceptance matrix plus unit and property tests.
set -euo pipefail
export LC_ALL=C
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
tools/test.sh
printf '== full acceptance matrix ==\n'
python3 tests/cli/run_acceptance.py --suite all --out build/test-results
printf 'make test-matrix: PASS\n'
