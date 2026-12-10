#!/usr/bin/env bash
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
lua_bin=${LUA:-$repo/.deps/lua-5.4.8/bin/lua}
case "$lua_bin" in
  /*) ;;
  *) lua_bin=$(command -v "$lua_bin") || {
    printf 'native dependency demo: cannot find Lua executable\n' >&2
    exit 2
  } ;;
esac
if [[ ! -x "$lua_bin" ]]; then
  printf 'native dependency demo: set LUA to an executable interpreter\n' >&2
  exit 2
fi

if [[ -n ${LUA_INCLUDE_DIR:-} ]]; then
  include_dir=$LUA_INCLUDE_DIR
else
  lua_prefix=$(CDPATH='' cd -- "$(dirname -- "$lua_bin")/.." && pwd)
  include_dir=$lua_prefix/include
fi
if [[ ! -f "$include_dir/lua.h" ]]; then
  printf 'native dependency demo: set LUA_INCLUDE_DIR to the matching Lua headers\n' >&2
  exit 2
fi

make -C "$repo" build LUA="$lua_bin" >/dev/null
work=$(mktemp -d "${TMPDIR:-/tmp}/require-lens-native-deps.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/deps" "$work/empty"
cc=${CC:-cc}

"$cc" -shared -fPIC "$repo/examples/native-dependencies/dependency.c" \
  -Wl,-soname,liblensdep.so -o "$work/deps/liblensdep.so"
"$cc" -shared -fPIC -I"$include_dir" \
  "$repo/examples/native-dependencies/module.c" -L"$work/deps" \
  -Wl,--no-as-needed -llensdep "-Wl,-rpath,\$ORIGIN/deps" -o "$work/demo.so"

clean_env=(env -i "PATH=${PATH:-/usr/bin:/bin}" \
  "PWD=$work" "LUA_PATH=$work/empty/?.lua" "LUA_CPATH=$work/?.so")

printf '%s\n' '== Initial load succeeds =='
"${clean_env[@]}" "$lua_bin" -e 'assert(require("demo").value == 9)'
printf '%s\n' '== Static report sees the embedded provider =='
"${clean_env[@]}" "$repo/bin/require-lens" --lua "$lua_bin" --format text --redact demo

mv -- "$work/deps/liblensdep.so" "$work/deps/liblensdep.hidden"
printf '%s\n' '== Actual require fails after the provider is hidden =='
if "${clean_env[@]}" "$lua_bin" -e 'require("demo")' >"$work/load.log" 2>&1; then
  printf 'native dependency demo: missing provider unexpectedly loaded\n' >&2
  exit 1
else
  python3 - "$lua_bin" "$work" "$work/load.log" <<'PY'
from pathlib import Path
import sys

interpreter, project, log_path = sys.argv[1:]
text = Path(log_path).read_text(errors="replace")
text = text.replace(project, "<project>").replace(interpreter, "<interpreter>")
for line in text.splitlines()[:4]:
    print(line)
PY
fi
printf '%s\n' '== Static report identifies the missing embedded candidate =='
"${clean_env[@]}" "$repo/bin/require-lens" --lua "$lua_bin" --format text --redact demo

mv -- "$work/deps/liblensdep.hidden" "$work/deps/liblensdep.so"
printf '%s\n' '== Corrected load succeeds after restoring the provider =='
"${clean_env[@]}" "$lua_bin" -e 'assert(require("demo").value == 9)'
