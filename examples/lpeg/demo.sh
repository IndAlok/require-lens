#!/usr/bin/env bash
# Demonstrate an LPeg C API mismatch and diagnose it.
set -euo pipefail
export LC_ALL=C
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$repo"
deps=${REQUIRE_LENS_DEPS:-$repo/.deps}
cache=${REQUIRE_LENS_CACHE:-$repo/.cache}
work=${REQUIRE_LENS_WORK:-$repo/build/demo}
for version in 5.3.6 5.4.8; do
  [[ -x "$deps/lua-$version/bin/lua" ]] || {
    printf 'run "make bootstrap" first (missing Lua %s)\n' "$version" >&2
    exit 2
  }
done
[[ -f "$cache/src/lpeg-1.1.0/lpvm.c" ]] || {
  printf 'run "make bootstrap" first (missing LPeg source)\n' >&2
  exit 2
}

lens=${REQUIRE_LENS:-$repo/bin/require-lens}
rm -rf -- "$work"
mkdir -p "$work/empty" "$work/modules/5.3.6" "$work/modules/5.4.8"
for version in 5.3.6 5.4.8; do
  gcc -shared -fPIC -O2 -I "$deps/lua-$version/include" \
    "$cache"/src/lpeg-1.1.0/*.c -o "$work/modules/$version/lpeg.so"
done

printf 'Host: %s %s %s\n' "$(uname -s)" "$(uname -r)" "$(uname -m)"
printf 'Compiler: %s\n' "$(gcc --version | head -1)"
printf 'Linker: %s\n' "$(ld --version | head -1)"
for version in 5.3.6 5.4.8; do
  printf 'Interpreter: %s\n' "$("$deps/lua-$version/bin/lua" -v 2>&1)"
done

for version in 5.3.6 5.4.8; do
  printf '\nDynamic symbols in the LPeg build for %s:\n' "$version"
  readelf --wide --dyn-syms "$work/modules/$version/lpeg.so" \
    | awk '$8 ~ /^(luaopen_lpeg|lua_newuserdata|lua_newuserdatauv)$/'
done

run_case() {
  local runtime=$1 build=$2 expected=$3 label=$4
  local lua="$deps/lua-$runtime/bin/lua"
  local require_out require_status
  set +e
  require_out=$(cd "$work" && env -i LC_ALL=C \
    LUA_PATH='./empty/?.lua' LUA_CPATH="./modules/$build/?.so" \
    "$lua" -e 'print(package.searchpath("lpeg", package.cpath))
      local p = require("lpeg")
      print(p.match(p.P("lua"), "lua"))' 2>&1)
  require_status=$?
  set -e
  printf '\n=== %s: Lua %s with LPeg built for %s ===\n' "$label" "$runtime" "$build"
  printf 'real require exit %s:\n%s\n' "$require_status" "$require_out"

  local lens_out lens_status
  set +e
  lens_out=$(cd "$work" && env -i LC_ALL=C PATH=/usr/bin:/bin \
    LUA_PATH='./empty/?.lua' LUA_CPATH="./modules/$build/?.so" \
    "$lens" --lua "$lua" lpeg 2>&1)
  lens_status=$?
  set -e
  printf 'Require Lens exit %s:\n%s\n' "$lens_status" "$lens_out"

  if [[ $expected == match ]]; then
    [[ $require_status -eq 0 && ${require_out##*$'\n'} == 4 ]]
    [[ $lens_status -eq 0 ]]
    [[ $lens_out != *ABI_IMPORT_HINT* ]]
  else
    [[ $require_status -ne 0 ]]
    [[ $require_out == *'undefined symbol: lua_newuserdata'* ]]
    [[ $lens_status -eq 3 ]]
    [[ $lens_out == *ABI_IMPORT_HINT* ]]
    [[ $lens_out == *'./modules/5.3.6/lpeg.so'* ]]
  fi
}

run_case 5.3.6 5.3.6 match 'matched 5.3'
run_case 5.4.8 5.3.6 mismatch 'mixed ABI'
run_case 5.4.8 5.4.8 match 'matched 5.4'
printf '\nDemo checks passed.\n'
