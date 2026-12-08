#!/usr/bin/env bash
# Fetch one hash-pinned source archive into the project-local cache and
# extract it. Usage: fetch.sh NAME URL SHA256 [CACHE_DIR]
set -euo pipefail
export LC_ALL=C
name=$1
url=$2
digest=$3
cache=${4:-.cache}
downloads="$cache/downloads"
srcroot="$cache/src"
mkdir -p "$downloads" "$srcroot"
archive="$downloads/$name"

verify() {
  printf '%s  %s\n' "$digest" "$archive" | sha256sum --check --status
}

if [[ -f "$archive" ]] && ! verify; then
  printf 'require-lens bootstrap: removing bad cached archive %s\n' "$archive" >&2
  rm -f -- "$archive"
fi
if [[ ! -f "$archive" ]]; then
  tmp="$archive.partial"
  rm -f -- "$tmp"
  if ! curl --fail --silent --show-error --location --retry 2 "$url" --output "$tmp"; then
    rm -f -- "$tmp"
    printf 'require-lens bootstrap: download failed: %s\n' "$url" >&2
    exit 1
  fi
  mv -f -- "$tmp" "$archive"
fi
if ! verify; then
  actual=$(sha256sum "$archive" | awk '{print $1}')
  printf 'require-lens bootstrap: SHA-256 mismatch for %s\n  expected %s\n  actual   %s\n' \
    "$name" "$digest" "$actual" >&2
  rm -f -- "$archive"
  exit 1
fi

stem=${name%.tar.gz}
marker="$srcroot/$stem/.require-lens-sha256"
if [[ ! -f "$marker" ]] || [[ $(cat "$marker") != "$digest" ]]; then
  rm -rf -- "${srcroot:?}/$stem"
  tar -xzf "$archive" -C "$srcroot"
  printf '%s\n' "$digest" > "$marker"
fi
printf '%s\n' "$srcroot/$stem"
