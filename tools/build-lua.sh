#!/usr/bin/env bash
# Build one pinned Lua interpreter into .deps/lua-<version> (or a variant
# directory). Usage: build-lua.sh VERSION VARIANT_NAME [EXTRA_MYCFLAGS]
set -euo pipefail
export LC_ALL=C
version=$1
variant=$2
extra_cflags=${3:-}
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cache_src="$repo/.cache/src/lua-$version"
dest="$repo/.deps/$variant"
build_dir="$repo/.deps/build/$variant"

if [[ -x "$dest/bin/lua" && -f "$dest/.require-lens-built" ]]; then
  printf 'already built: %s\n' "$dest"
  exit 0
fi
rm -rf -- "$dest" "$build_dir"
mkdir -p "$(dirname -- "$dest")" "$build_dir"
cp -a "$cache_src/." "$build_dir/"
if [[ "$variant" == *-int32 ]]; then
  # On x86-64, Lua's LUA_32BITS switch still selects a 64-bit long.
  # Force the dedicated variant to a true 32-bit int in this copied tree.
  sed -i 's/^#define LUA_INT_TYPE\tLUA_INT_DEFAULT/#define LUA_INT_TYPE\tLUA_INT_INT/' \
    "$build_dir/src/luaconf.h"
fi
jobs=${JOBS:-2}
case "$version" in
  5.1.*)
    make -C "$build_dir/src" -j"$jobs" all \
      MYCFLAGS="-DLUA_USE_POSIX -DLUA_USE_DLOPEN ${extra_cflags}" \
      MYLIBS="-ldl -Wl,-E" >"$build_dir/build.log" 2>&1 || {
        cat "$build_dir/build.log" >&2; exit 1; }
    ;;
  5.2.*)
    make -C "$build_dir/src" -j"$jobs" all \
      SYSCFLAGS="-DLUA_USE_POSIX -DLUA_USE_DLOPEN ${extra_cflags}" \
      SYSLIBS="-ldl -Wl,-E" >"$build_dir/build.log" 2>&1 || {
        cat "$build_dir/build.log" >&2; exit 1; }
    ;;
  5.3.*|5.4.*|5.5.*)
    make -C "$build_dir/src" -j"$jobs" all \
      SYSCFLAGS="-DLUA_USE_DLOPEN -DLUA_USE_POSIX ${extra_cflags}" \
      SYSLDFLAGS=-Wl,-E SYSLIBS=-ldl >"$build_dir/build.log" 2>&1 || {
        cat "$build_dir/build.log" >&2; exit 1; }
    ;;
  *)
    make -C "$build_dir" -j"$jobs" generic >"$build_dir/build.log" 2>&1 || {
      cat "$build_dir/build.log" >&2; exit 1; }
    ;;
esac
# Lua's own install target does not quote INSTALL_TOP and the repository
# path may contain spaces, so install the artifacts directly.
mkdir -p "$dest/bin" "$dest/include" "$dest/lib"
cp -f "$build_dir/src/lua" "$build_dir/src/luac" "$dest/bin/"
cp -f "$build_dir/src/liblua.a" "$dest/lib/"
for header in lua.h luaconf.h lualib.h lauxlib.h lua.hpp; do
  if [[ -f "$build_dir/src/$header" ]]; then
    cp -f "$build_dir/src/$header" "$dest/include/"
  fi
done
printf 'built Lua %s (%s) into %s\n' "$version" "$variant" "$dest"
touch "$dest/.require-lens-built"
