#!/usr/bin/env bash
set -euo pipefail
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
version=$(cat VERSION)
lua_bin=${LUA:-}
if [[ -z "$lua_bin" ]]; then
  if [[ -x .deps/lua-5.3.6/bin/lua ]]; then
    lua_bin=.deps/lua-5.3.6/bin/lua
  elif command -v lua >/dev/null 2>&1; then
    lua_bin=$(command -v lua)
  else
    printf 'require-lens: run "make bootstrap" first (no Lua available to build the bundle)\n' >&2
    exit 2
  fi
fi
mkdir -p build/bin
"$lua_bin" tools/bundle.lua src build/require-lens.lua "$version"
cp src/compile-probe.lua build/compile-probe.lua
cp src/source_deps.lua build/source-deps.lua
cp bin/require-lens build/bin/require-lens
chmod 0755 build/bin/require-lens
printf 'built bundle: build/require-lens.lua\n'
