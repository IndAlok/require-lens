#!/usr/bin/env bash
# Verify the cooperative adapter against checksum-pinned Neovim releases.
set -euo pipefail
export LC_ALL=C
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

test_release() {
  local version=$1 expected=$2 archive="$work/nvim-$1-linux-x86_64.tar.gz"
  local url="https://github.com/neovim/neovim/releases/download/v$version/nvim-linux-x86_64.tar.gz"
  curl --fail --silent --show-error --location --retry 2 "$url" --output "$archive"
  if ! printf '%s  %s\n' "$expected" "$archive" | sha256sum --check --status; then
    printf 'Neovim %s release archive SHA-256 mismatch\n' "$version" >&2
    exit 1
  fi
  mkdir "$work/nvim-$version"
  tar -xzf "$archive" -C "$work/nvim-$version"
  python3 "$repo/tests/neovim/test_neovim.py" \
    --nvim "$work/nvim-$version/nvim-linux-x86_64/bin/nvim"
}

test_release 0.12.6 \
  474430d53e6264f6d6dd18db42d6dc9df3a1b56ca9e88a325bbf860e1a811d87
test_release 0.13.0 \
  c5729f72f4e1928b5a986237f6b9e0751471724734389c3d6110dab857a805a0
printf 'test-neovim: PASS\n'
