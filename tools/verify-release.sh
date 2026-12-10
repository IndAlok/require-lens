#!/usr/bin/env bash
# Cold-install verification: unpack the archive, install to a caller-owned
# prefix with spaces, run smoke tests through PATH, then uninstall.
set -euo pipefail
export LC_ALL=C
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
version=$(cat VERSION)
name=require-lens-$version
tools/dist.sh >/dev/null
first_hashes=$(cat dist/SHA256SUMS)
tools/dist.sh >/dev/null
[[ "$first_hashes" == "$(cat dist/SHA256SUMS)" ]] || {
  printf 'release archives are not reproducible\n' >&2
  exit 1
}
(
  cd dist
  sha256sum -c SHA256SUMS
)
base=$(mktemp -d)
trap 'rm -rf -- "$base"' EXIT
work="$base/release check λ"
mkdir -p "$work/unpacked" "$work/prefix with space" "$work/other cwd"
tar -xzf "dist/$name.tar.gz" -C "$work/unpacked"
release_dir="$work/unpacked/$name"
# The Linux tar and portable ZIP must agree byte for byte on shared files.
python3 - "$release_dir" "dist/$name-portable.zip" <<'PYTHON'
from pathlib import Path
import sys
import zipfile

root, archive = Path(sys.argv[1]), Path(sys.argv[2])
with zipfile.ZipFile(archive) as package:
    for name in package.namelist():
        relative = Path(name).relative_to(root.name)
        assert package.read(name) == (root / relative).read_bytes(), relative
PYTHON
make -C "$release_dir" install PREFIX="$work/prefix with space" >/dev/null
prefix="$work/prefix with space"
lua54="$repo/.deps/lua-5.4.8/bin/lua"

run_installed() {
  (cd "$work/other cwd" && env -i LC_ALL=C PATH="$prefix/bin:/usr/bin:/bin" \
    LUA_PATH='' LUA_CPATH='' require-lens --lua "$lua54" --format json math > "$work/out.json")
}
run_installed
(cd "$work/other cwd" && env -i LC_ALL=C PATH="$prefix/bin:/usr/bin:/bin" \
  require-lens --lua "$lua54" --trace-load math --format json > "$work/observed.json")
python3 - "$work/observed.json" <<'PYTHON'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    result = json.load(stream)
assert result["operation"] == "trace-load" and result["outcome"] == "returned", result
PYTHON
grep -q '"code": "ALREADY_LOADED"' "$work/out.json"
grep -q '"outcome": "located"' "$work/out.json"
[[ -s "$prefix/share/require-lens/diagnostics.lua" ]]
[[ -s "$prefix/share/require-lens/compile-probe.lua" ]]
[[ -s "$prefix/share/require-lens/source-deps.lua" ]]
[[ -s "$prefix/share/require-lens/observed.lua" ]]
[[ -s "$prefix/bin/windows_job.py" ]]
cmp "$prefix/share/require-lens/luarocks-loader.lua" \
  "$release_dir/examples/adapters/luarocks_loader.lua"
[[ -s "$prefix/share/doc/require-lens/docs/schemas/require-lens-observation-v1.schema.json" ]]
[[ -s "$prefix/share/doc/require-lens/examples/adapters/fennel_cache.lua" ]]
[[ -s "$prefix/share/doc/require-lens/examples/adapters/luarocks_loader.lua" ]]
[[ -s "$prefix/share/doc/require-lens/examples/adapters/neovim.lua" ]]
[[ -s "$prefix/share/doc/require-lens/docs/schemas/require-lens-report-v1.schema.json" ]]
[[ -s "$prefix/share/doc/require-lens/docs/schemas/require-lens-report-v2.schema.json" ]]
[[ -s "$prefix/share/doc/require-lens/docs/schemas/require-lens-report-v3.schema.json" ]]
[[ -s "$prefix/share/doc/require-lens/docs/schemas/require-lens-report-v4.schema.json" ]]
[[ -s "$prefix/share/doc/require-lens/docs/schemas/require-lens-snapshot-v1.schema.json" ]]
[[ -s "$prefix/share/doc/require-lens/docs/schemas/require-lens-snapshot-v2.schema.json" ]]
[[ -s "$prefix/share/doc/require-lens/docs/schemas/require-lens-snapshot-comparison-v1.schema.json" ]]

cat > "$work/snapshot.lua" <<'LUA'
local rl = dofile(arg[1])
local before = assert(rl.snapshot_json())
local roundtrip = assert(rl.encode_snapshot(assert(rl.decode_snapshot(before))))
local compared = assert(rl.compare_snapshot_json(before, roundtrip))
assert(compared.outcome == "identical")
io.write(before)
LUA
env -i LC_ALL=C PATH="/usr/bin:/bin" "$lua54" "$work/snapshot.lua" \
  "$prefix/share/require-lens/diagnostics.lua" > "$work/snapshot.json"
grep -q '"observation":"cooperative-live"' "$work/snapshot.json"

cat > "$work/context-snapshot.lua" <<'LUA'
local rl = dofile(arg[1])
local environment = { LUA_PATH = false, LUA_CPATH = false }
for minor = 1, 5 do
  environment["LUA_PATH_5_" .. minor] = false
  environment["LUA_CPATH_5_" .. minor] = false
end
local context = { cwd = arg[2], environment = environment }
local snapshot = assert(rl.snapshot_context(context))
local redacted = assert(rl.redact_snapshot(snapshot, { path_prefixes = { arg[2] } }))
assert(rl.compare_snapshots(snapshot, snapshot).outcome == "identical")
io.write(assert(rl.encode_snapshot(redacted)))
LUA
env -i LC_ALL=C PATH="/usr/bin:/bin" "$lua54" "$work/context-snapshot.lua" \
  "$prefix/share/require-lens/diagnostics.lua" "$work/other cwd" > "$work/context-snapshot.json"
grep -q '"schema_version":2' "$work/context-snapshot.json"
grep -q '"redacted":true' "$work/context-snapshot.json"
if grep -Fq "$work/other cwd" "$work/context-snapshot.json"; then
  printf 'redacted context snapshot exposed the installation path\n' >&2
  exit 1
fi

python3 - "$work/snapshot.json" "$work/snapshot-changed.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    snapshot = json.load(source)
snapshot["package"]["path"] += ";release-check/?.lua"
with open(sys.argv[2], "w", encoding="utf-8") as output:
    json.dump(snapshot, output)
PY
set +e
(cd "$work/other cwd" && env -i LC_ALL=C PATH="$prefix/bin:/usr/bin:/bin" \
  require-lens --lua "$lua54" --compare-snapshots "$work/snapshot.json" \
  "$work/snapshot-changed.json" --format json --redact > "$work/comparison.json")
comparison_status=$?
set -e
[[ "$comparison_status" -eq 1 ]]
grep -q '"outcome":"different"' "$work/comparison.json"
grep -q '"redacted":true' "$work/comparison.json"
set +e
env -i LC_ALL=C PATH="/usr/bin:/bin" python3 "$prefix/bin/require-lens.py" \
  --lua "$lua54" --compare-snapshots "$work/snapshot.json" \
  "$work/snapshot-changed.json" --format json --redact > "$work/comparison-python.json"
python_comparison_status=$?
set -e
[[ "$python_comparison_status" -eq 1 ]]
grep -q '"outcome":"different"' "$work/comparison-python.json"
grep -q '"redacted":true' "$work/comparison-python.json"

# Run acceptance cases through the installed launcher from a different cwd.
(
  cd "$work/other cwd"
  REQUIRE_LENS_LAUNCHER="$prefix/bin/require-lens" \
  REQUIRE_LENS_BUNDLE="$prefix/share/require-lens/require-lens.lua" \
    python3 "$repo/tests/cli/run_acceptance.py" --version 5.4.8 \
      --cases r01 r02 r03 r04 r05 r06 r14 --out "$work/results" >/dev/null
)

printf 'keep me\n' > "$prefix/keep-me.txt"
make -C "$release_dir" install PREFIX="$prefix" >/dev/null
run_installed
printf 'edited by owner\n' >> "$prefix/share/doc/require-lens/README.md"
if make -C "$release_dir" uninstall PREFIX="$prefix" > "$work/refusal.log" 2>&1; then
  printf 'uninstall discarded an edited file\n' >&2
  exit 1
fi
grep -q 'installed file was modified' "$work/refusal.log"
grep -q 'edited by owner' "$prefix/share/doc/require-lens/README.md"
cp "$release_dir/README.md" "$prefix/share/doc/require-lens/README.md"
make -C "$release_dir" uninstall PREFIX="$prefix" >/dev/null
[[ -f "$prefix/keep-me.txt" ]]
[[ ! -e "$prefix/bin/require-lens" ]]
[[ ! -e "$prefix/share/require-lens/require-lens.lua" ]]
[[ ! -e "$prefix/share/doc/require-lens/examples/adapters/fennel_cache.lua" ]]
[[ ! -e "$prefix/share/doc/require-lens/examples/adapters/luarocks_loader.lua" ]]
[[ ! -e "$prefix/share/doc/require-lens/examples/adapters/neovim.lua" ]]
[[ ! -e "$prefix/share/require-lens/compile-probe.lua" ]]
[[ ! -e "$prefix/share/require-lens/source-deps.lua" ]]
[[ ! -e "$prefix/share/doc/require-lens/docs/schemas/require-lens-snapshot-comparison-v1.schema.json" ]]
[[ ! -e "$prefix/share/doc/require-lens/docs/schemas/require-lens-snapshot-v2.schema.json" ]]
printf 'verify-release: PASS\n'
