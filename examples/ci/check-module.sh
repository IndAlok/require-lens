#!/usr/bin/env bash
# Example CI gate for a staged install tree.
# Required environment:
#   LUA_BIN          absolute path to the stock interpreter under test
#   STAGED_TREE      directory containing the module's native/Lua tree
#   MODULES          whitespace-separated module names to check
# Optional:
#   LUA_PATH         path value for the child (default: ./empty/?.lua)
#   ARTIFACT_DIR     raw JSON output directory (default: require-lens-reports)
#   FAIL_ON_UNCERTAIN=1  make exit 3 fail the step
#   REQUIRE_LENS     Require Lens launcher (default: require-lens on PATH)
set -uo pipefail
set -f
export LC_ALL=C

: "${LUA_BIN:?set LUA_BIN to the stock interpreter under test}"
: "${STAGED_TREE:?set STAGED_TREE to the staged install tree}"
: "${MODULES:?set MODULES to the module names to check}"
artifact_dir=${ARTIFACT_DIR:-require-lens-reports}
lens=${REQUIRE_LENS:-require-lens}
mkdir -p "$artifact_dir"
export LUA_PATH=${LUA_PATH:-./empty/?.lua}
export LUA_CPATH="$STAGED_TREE/?.so${LUA_CPATH:+;$LUA_CPATH}"

overall=0
for module in $MODULES; do
  safe_name=$(printf '%s' "$module" | tr -c 'A-Za-z0-9_.-' '_')
  out="$artifact_dir/$safe_name.json"
  err="$artifact_dir/$safe_name.stderr"
  "$lens" --lua "$LUA_BIN" --format json "$module" >"$out" 2>"$err"
  status=$?
  valid=1
  if [[ $status -eq 0 || $status -eq 1 || $status -eq 3 ]]; then
    if python3 - "$out" <<'PY'
import json, sys
with open(sys.argv[1], "rb") as handle:
    doc = json.load(handle)
assert doc.get("schema_version") == 1
assert isinstance(doc.get("findings"), list)
PY
    then
      valid=0
    fi
  fi
  if [[ $status -eq 2 || $valid -ne 0 ]]; then
    printf 'DIAGNOSTIC ERROR: %s (exit %s; see %s)\n' "$module" "$status" "$err"
    overall=1
  elif [[ $status -eq 1 ]]; then
    printf 'PROVEN FAILURE: %s (see %s)\n' "$module" "$out"
    overall=1
  elif [[ $status -eq 3 ]]; then
    if [[ ${FAIL_ON_UNCERTAIN:-0} == 1 ]]; then
      printf 'UNCERTAIN (configured to fail): %s (see %s)\n' "$module" "$out"
      overall=1
    else
      printf 'NEEDS REVIEW: %s (see %s)\n' "$module" "$out"
    fi
  else
    printf 'PASS: %s\n' "$module"
  fi
done
exit "$overall"
