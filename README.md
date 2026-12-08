# Require Lens

Require Lens shows how a fresh stock Lua interpreter searches for a module and
checks static evidence that a native module can load. It does not load or run
the module.

## Install

Download the Linux archive and `SHA256SUMS` from
[GitHub Releases](https://github.com/IndAlok/require-lens/releases). The archive
targets Linux x86-64. Verify and install it with Python 3.9+:

```sh
sha256sum --ignore-missing -c SHA256SUMS
tar -xf require-lens-1.0.0.tar.gz
cd require-lens-1.0.0
make install PREFIX="$HOME/.local"
```

Add `$HOME/.local/bin` to `PATH` to run `require-lens` by name.

Use the portable ZIP on macOS, Windows, or Linux without GNU inspection tools.
It runs with Python 3.9+ and a stock Lua 5.3, 5.4 or 5.5 interpreter. See
[platform support](docs/platform-support.md) for the checks available on each
system. The Linux shell launcher requires `/bin/sh`, GNU `stat` and GNU
`readelf`.

## Use

Pass the absolute path to the Lua interpreter you want to inspect:

```sh
require-lens --lua /absolute/path/to/lua --format json lpeg
```

For the portable ZIP, run `bin/require-lens.py` with Python:

```sh
python3 /path/to/require-lens-1.0.0/bin/require-lens.py \
  --lua /absolute/path/to/lua --format json lpeg
```

On Windows, use `py -3` in place of `python3`.

Exit codes: `0` located, `1` proven failure, `2` usage or tool error, `3`
uncertain. A located result is a static preflight; it does not guarantee the
module will run.

## Build from a source checkout

```sh
make bootstrap
make build
./bin/require-lens --lua "$PWD/.deps/lua-5.4.8/bin/lua" lpeg
```

`make bootstrap` downloads hash-pinned Lua and LPeg sources and builds the
test interpreters. Build dependencies are a C compiler, GNU Make, curl, tar
and sha256sum. Tests also need Python 3.10+ and GNU `readelf`.

## Source checkout targets

These development targets run from a source checkout. The Linux archive only
provides `make install` and `make uninstall`.

| Target | Purpose |
| --- | --- |
| `make bootstrap` | Fetch pinned sources and build Lua interpreters |
| `make build` | Build the standalone bundle and launcher |
| `make test` | Run unit, property and CLI tests |
| `make test-matrix` | Run integration tests across pinned Lua versions |
| `make demo` | Show a native module ABI mismatch |
| `make dist` | Build the Linux archive and checksums |
| `make install PREFIX=...` | Install under a chosen prefix |
| `make uninstall PREFIX=...` | Remove files owned by that install |
| `make verify-release` | Check the archive and a clean install |

## Documentation

- [Platform support](docs/platform-support.md)
- [CI example](docs/ci.md)
- [Report schema](docs/report-schema.md)
- [Limits](docs/limits.md)
- [Redacting reports](docs/redaction.md)
- [ABI demo](docs/demo.md)
