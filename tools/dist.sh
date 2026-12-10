#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
umask 022
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
name=require-lens-$(cat VERSION)
[[ -f build/require-lens.lua ]] || tools/bundle.sh >/dev/null
mkdir -p dist
tmp=$(mktemp -d "$repo/dist/.package.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
python3 tools/package_content.py "$tmp/$name"
mtime=${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct -- . 2>/dev/null || true)}
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@${mtime:-0}" \
  --format=gnu -C "$tmp" -cf - "$name" | gzip -n -9 > "$tmp/$name.tar.gz"
python3 tools/portable-ci.py pack --output-dir "$tmp" >/dev/null
(cd "$tmp" && sha256sum "$name.tar.gz" "$name-portable.zip" > SHA256SUMS)
mv -- "$tmp/$name.tar.gz" "$tmp/$name-portable.zip" "$tmp/SHA256SUMS" dist/
cat dist/SHA256SUMS
