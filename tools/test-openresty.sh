#!/usr/bin/env bash
# Build and test the adapter against a checksum-pinned OpenResty release.
set -euo pipefail
export LC_ALL=C
export PATH="/usr/sbin:/sbin:$PATH"
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

version=1.31.9.1
archive="$work/openresty-$version.tar.gz"
signature="$archive.asc"
keyfile="$work/openresty-release-key.asc"
source="$work/openresty-$version"
prefix="$work/install"
expected=71d49935bdc186dafc1f4b0a8ba44dba1bf4abc8ca52d4621f2039ec8fdcc95f
fingerprint=25451EB088460026195BD62CB550E09EA0E98066

if ! [[ ${JOBS:-2} =~ ^[1-9][0-9]*$ ]]; then
  printf 'JOBS must be a positive integer\n' >&2
  exit 2
fi

curl --fail --silent --show-error --location --retry 2 \
  "https://openresty.org/download/openresty-$version.tar.gz" \
  --output "$archive"
curl --fail --silent --show-error --location --retry 2 \
  "https://openresty.org/download/openresty-$version.tar.gz.asc" \
  --output "$signature"
curl --fail --silent --show-error --location --retry 2 \
  "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$fingerprint" \
  --output "$keyfile"
if ! printf '%s  %s\n' "$expected" "$archive" | sha256sum --check --status; then
  printf 'OpenResty %s source archive SHA-256 mismatch\n' "$version" >&2
  exit 1
fi
export GNUPGHOME="$work/gnupg"
mkdir -m 0700 "$GNUPGHOME"
gpg --batch --import "$keyfile" >"$work/key-import.log" 2>&1
actual_fingerprint=$(gpg --batch --with-colons --fingerprint "$fingerprint" \
  | awk -F: '$1 == "fpr" { print $10; exit }')
if [[ "$actual_fingerprint" != "$fingerprint" ]]; then
  printf 'OpenResty release key fingerprint mismatch: %s\n' \
    "$actual_fingerprint" >&2
  exit 1
fi
if ! gpg --batch --status-fd 1 --verify "$signature" "$archive" \
  >"$work/signature.log" 2>&1; then
  cat "$work/signature.log" >&2
  exit 1
fi
if ! grep -Fq "[GNUPG:] VALIDSIG $fingerprint " "$work/signature.log"; then
  cat "$work/signature.log" >&2
  printf 'OpenResty archive signature did not use the pinned release key\n' >&2
  exit 1
fi
tar -xzf "$archive" -C "$work"

cd "$source"
if ! timeout 300 ./configure -j"${JOBS:-2}" --prefix="$prefix" \
  --with-pcre-jit >"$work/configure.log" 2>&1; then
  tail -n 80 "$work/configure.log" >&2
  exit 1
fi
if ! timeout 900 make -j"${JOBS:-2}" >"$work/build.log" 2>&1; then
  tail -n 120 "$work/build.log" >&2
  exit 1
fi
if ! timeout 120 make install >"$work/install.log" 2>&1; then
  tail -n 80 "$work/install.log" >&2
  exit 1
fi

python3 "$repo/tests/openresty/test_openresty.py" \
  --openresty "$prefix/bin/openresty"
printf 'test-openresty: PASS\n'
