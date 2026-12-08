#!/usr/bin/env bash
# Build a reproducible versioned release archive and SHA256SUMS.
set -euo pipefail
export LC_ALL=C
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"
version=$(cat VERSION)
name=require-lens-$version
[[ -f build/require-lens.lua ]] || tools/bundle.sh >/dev/null
rm -rf -- dist
stage="$repo/dist/stage/$name"
mkdir -p "$stage/bin" "$stage/share/require-lens" "$stage/docs"
cp bin/require-lens "$stage/bin/require-lens"
cp build/require-lens.lua "$stage/share/require-lens/require-lens.lua"
cp VERSION "$stage/share/require-lens/VERSION"
cp VERSION "$stage/VERSION"
cp Makefile "$stage/Makefile"
cp LICENSE THIRD-PARTY-NOTICES.md README.md CHANGELOG.md "$stage/"
mkdir -p "$stage/tools" "$stage/examples/ci"
cp tools/install.sh "$stage/tools/install.sh"
cp tools/install.py "$stage/tools/install.py"
cp -R docs/. "$stage/docs"
cp examples/ci/check-module.sh "$stage/examples/ci/check-module.sh"
chmod 0755 "$stage/bin/require-lens" "$stage/tools/install.sh"
chmod -R a+rX,u+w,go-w "$stage"
chmod 0755 "$stage/bin/require-lens" "$stage/tools/install.sh"
chmod 0755 "$stage/examples/ci/check-module.sh"
# The release Makefile contains install targets only.
cp tools/release-Makefile "$stage/Makefile"
chmod 0644 "$stage/Makefile"

mtime=$(git log -1 --format=%ct -- . 2>/dev/null || printf '0')
if [[ -z "$mtime" ]]; then mtime=0; fi
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$mtime" \
  --format=gnu -C "$repo/dist/stage" -cf "$repo/dist/$name.tar" "$name"
gzip -n -9 -c "$repo/dist/$name.tar" > "$repo/dist/$name.tar.gz"
rm -f "$repo/dist/$name.tar"
rm -rf -- "$repo/dist/stage"
(
  cd "$repo/dist"
  sha256sum "$name.tar.gz" > SHA256SUMS
)
printf 'built %s\n' "dist/$name.tar.gz"
cat "$repo/dist/SHA256SUMS"
