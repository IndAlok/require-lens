#!/usr/bin/env bash
# Fast deterministic offline suite: unit + property tests on every pinned
# interpreter, then the fast CLI acceptance cases.
set -euo pipefail
export LC_ALL=C
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
for version in 5.3.6 5.4.8 5.5.1; do
  [[ -x ".deps/lua-$version/bin/lua" ]] || {
    printf 'run "make bootstrap" first (missing Lua %s)\n' "$version" >&2
    exit 2
  }
done
[[ -f build/require-lens.lua ]] || tools/bundle.sh >/dev/null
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
for version in 5.3.6 5.4.8 5.5.1; do
  lua=".deps/lua-$version/bin/lua"
  printf '== unit tests under Lua %s ==\n' "$version"
  "$lua" tests/unit/run-unit.lua "$repo" >/dev/null
  printf '== property tests under Lua %s ==\n' "$version"
  export RL_LUA_BIN="$repo/$lua"
  for property in tests/pbt/prop*.lua; do
    "$lua" tests/pbt/run-pbt.lua "$repo" "$property" >/dev/null
  done
  printf '== fast CLI tests under Lua %s ==\n' "$version"
  python3 tests/cli/run_acceptance.py --version "$version" --suite fast \
    --out build/test-results >/dev/null
done
printf 'make test: PASS\n'
