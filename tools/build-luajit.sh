#!/usr/bin/env bash
# Build a commit-pinned LuaJIT 2.1 interpreter into .deps.
set -euo pipefail
export LC_ALL=C
revision=$1
variant=$2
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cache_src="$repo/.cache/src/LuaJIT-$revision"
dest="$repo/.deps/$variant"
build_dir="$repo/.deps/build/$variant"

if [[ -x "$dest/bin/lua" && -f "$dest/.require-lens-built" ]]; then
  printf 'already built: %s\n' "$dest"
  exit 0
fi
[[ -f "$cache_src/Makefile" ]] || {
  printf 'build-luajit: missing pinned source tree %s (run make bootstrap first)\n' "$cache_src" >&2
  exit 2
}
rm -rf -- "$dest" "$build_dir"
mkdir -p "$build_dir"
cp -a "$cache_src/." "$build_dir/"
jobs=${JOBS:-2}
make -C "$build_dir" -j"$jobs" >"$build_dir/build.log" 2>&1 || {
  cat "$build_dir/build.log" >&2; exit 1; }
temporary_prefix=$(mktemp -d "${TMPDIR:-/tmp}/require-lens-luajit.XXXXXX")
trap 'rm -rf -- "$temporary_prefix"' EXIT
make -C "$build_dir" install PREFIX="$temporary_prefix" >"$build_dir/install.log" 2>&1 || {
  cat "$build_dir/install.log" >&2; exit 1; }
mkdir -p "$dest"
cp -a "$temporary_prefix/." "$dest/"
if [[ ! -x "$dest/bin/lua" ]]; then
  luajit_bin=$(find "$dest/bin" -maxdepth 1 -type f -name 'luajit*' -print -quit)
  [[ -n "$luajit_bin" ]] || { printf 'build-luajit: installed executable not found\n' >&2; exit 1; }
  ln -s "${luajit_bin##*/}" "$dest/bin/lua"
fi
printf '%s\n' "$revision" > "$dest/.require-lens-built"
printf 'built LuaJIT commit %s into %s\n' "$revision" "$dest"
