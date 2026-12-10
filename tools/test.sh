#!/usr/bin/env bash
# Fast deterministic offline suite: unit + property tests on every pinned
# interpreter, then the fast CLI acceptance cases.
set -euo pipefail
export LC_ALL=C
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
runtime_dir() {
  case "$1" in
    5.1.5) printf '%s' 'lua-5.1.5-posix' ;;
    5.2.4) printf '%s' 'lua-5.2.4-posix' ;;
    luajit-2.1) printf '%s' 'luajit-2.1' ;;
    *) printf 'lua-%s' "$1" ;;
  esac
}
for version in 5.1.5 5.2.4 5.3.6 5.4.8 5.4.8-int32 5.5.1 luajit-2.1; do
  variant=$(runtime_dir "$version")
  [[ -x ".deps/$variant/bin/lua" ]] || {
    printf 'run "make bootstrap" first (missing Lua %s)\n' "$version" >&2
    exit 2
  }
done
[[ -f build/require-lens.lua ]] || tools/bundle.sh >/dev/null
printf '== portable archive extraction tests ==\n'
python3 tests/test_portable_ci.py >/dev/null
printf '== supervised CLI modes ==\n'
python3 tests/test_observed_cli.py --lua .deps/lua-5.4.8/bin/lua
printf '== built launchers ==\n'
lua54="$repo/.deps/lua-5.4.8/bin/lua"
build/bin/require-lens --lua "$lua54" --format json math >/dev/null
build/bin/require-lens --lua "$lua54" --trace-load math --format json >/dev/null
python3 build/bin/require-lens.py --lua "$lua54" --doctor --format json >/dev/null
printf '== benchmark harness tests ==\n'
python3 tests/test_benchmark.py >/dev/null
check_dir=$(mktemp -d)
trap 'rm -rf -- "$check_dir"' EXIT
.deps/lua-5.3.6/bin/lua tools/bundle.lua src "$check_dir/bundle-a.lua" "$(cat VERSION)"
.deps/lua-5.3.6/bin/lua tools/bundle.lua src "$check_dir/bundle-b.lua" "$(cat VERSION)"
cmp "$check_dir/bundle-a.lua" "$check_dir/bundle-b.lua"
cmp "$check_dir/bundle-a.lua" build/require-lens.lua
if grep -F "$repo" build/require-lens.lua >/dev/null; then
  printf 'bundle contains an absolute build-host path\n' >&2
  exit 1
fi
for version in 5.1.5 5.2.4 5.3.6 5.4.8 5.4.8-int32 5.5.1 luajit-2.1; do
  if [[ "$version" == luajit-2.1 ]]; then
    lua=.deps/luajit-2.1/bin/lua
  else
    lua=".deps/$(runtime_dir "$version")/bin/lua"
  fi
  printf '== unit tests under Lua %s ==\n' "$version"
  "$lua" tests/unit/run-unit.lua "$repo" >/dev/null
  printf '== property tests under Lua %s ==\n' "$version"
  export RL_LUA_BIN="$repo/$lua"
  for property in tests/pbt/prop*.lua; do
    "$lua" tests/pbt/run-pbt.lua "$repo" "$property" >/dev/null
  done
  "$lua" tests/fuzz/source_coverage.lua 200
  printf '== fast CLI tests under Lua %s ==\n' "$version"
  python3 tests/cli/run_acceptance.py --version "$version" --suite fast \
    --out build/test-results >/dev/null
done
printf 'make test: PASS\n'
