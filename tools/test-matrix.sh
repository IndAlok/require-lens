#!/usr/bin/env bash
# Full pinned-interpreter acceptance matrix plus unit and property tests.
set -euo pipefail
export LC_ALL=C
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
tools/test.sh
printf '== pinned Fennel integration matrix ==\n'
fennel_work=$(mktemp -d)
trap 'rm -rf -- "$fennel_work"' EXIT
for version in 5.1.5 5.2.4 5.3.6 5.4.8 5.4.8-int32 5.5.1 luajit-2.1; do
  case "$version" in
    5.1.5) lua=.deps/lua-5.1.5-posix/bin/lua ;;
    5.2.4) lua=.deps/lua-5.2.4-posix/bin/lua ;;
    5.4.8-int32) lua=.deps/lua-5.4.8-int32/bin/lua ;;
    luajit-2.1) lua=.deps/luajit-2.1/bin/lua ;;
    *) lua=".deps/lua-$version/bin/lua" ;;
  esac
  printf '  Fennel on %s\n' "$version"
  python3 tests/fennel/test_fennel.py --lua "$lua" --work "$fennel_work" >/dev/null
done
printf '== full acceptance matrix ==\n'
python3 tests/cli/run_acceptance.py --suite all --out build/test-results
printf '== native dependency demonstration ==\n'
examples/native-dependencies/demo.sh >build/native-dependency-demo.log
printf 'make demo-native-dependencies: PASS\n'
printf 'make test-matrix: PASS\n'
