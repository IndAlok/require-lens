# Require Lens

Require Lens explains how a fresh stock Lua interpreter searches for a module
and checks static evidence that can explain native loading failures. It never
loads or runs the target module.

`package.searchpath` can find a matching file in one path. It does not account
for `package.loaded`, `package.preload`, the order of Lua and C searchers,
shadowed candidates, or the selected native file's architecture and exported
symbols. Require Lens reports those stages and evidence for the chosen file.
On Linux, the shell launcher also records direct ELF dependency and search-path
declarations. It does not claim to resolve those dependencies.

Excerpt from the captured `make demo` run with Lua 5.4.8 and LPeg built for
Lua 5.3.6:

```text
./modules/5.3.6/lpeg.so
./modules/5.3.6/lpeg.so: undefined symbol: lua_newuserdata
Likely C API mismatch. The selected file './modules/5.3.6/lpeg.so' has a strong undefined import of lua_newuserdata. A standard Lua 5.4 build uses lua_newuserdatauv for this operation, so the import likely reflects a build against older C API headers. A custom compatibility shim or a dependency could change runtime behavior; this is a hypothesis, not an identified header version.
```

`package.searchpath` finds the same file, but cannot identify the imported
symbol. Require Lens reports a likely API mismatch without loading LPeg. The
[reproducible demo](docs/demo.md) includes the compatible and incompatible
cases and full captured output.

An optional Lua library can snapshot an initialized application's package
state, accept explicitly supplied CWD and Lua path context, redact exported
snapshots, and compare them offline. It can also trace searchers when explicitly
enabled. Tracing executes the application's callbacks in that process; passive
snapshots do not. See the [library API](docs/library-api.md), the
[v1 snapshot schema](docs/schemas/require-lens-snapshot-v1.schema.json), and the
[v2 context snapshot schema](docs/schemas/require-lens-snapshot-v2.schema.json).

Compare two saved snapshots with the portable CLI:

```sh
require-lens --lua /absolute/path/to/lua \
  --compare-snapshots before.json after.json --format json --redact
```

The command invokes the selected interpreter only to run Require Lens's
snapshot parser. It does not invoke snapshot searchers, loaders or module code.
Inputs are regular files capped at 8 MiB each. Exit codes are `0` for
identical, `1` for different, `2` for invalid input or tool error, and `3` when
the comparison is incomplete. The helper has a 10-second timeout, an 8 MiB
stdout cap and a 64 KiB stderr cap. See the
[comparison schema](docs/schemas/require-lens-snapshot-comparison-v1.schema.json).

For static source dependencies, `--dependency-graph` resolves direct literal
calls; `--dependency-graph-depth 1|2|3` opts into bounded recursive source
scanning and emits report schema v4. Both modes compile source without invoking
module chunks and mark the graph incomplete.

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

For a pinned Linux package and development shell on Nix x86-64 or ARM64, see
the [Nix guide](docs/nix.md).

For LuaRocks loader and multiple-tree diagnostics, see the
[LuaRocks guide](docs/luarocks.md).

For cooperative inspection and tracing inside a trusted Neovim session, see
the [Neovim guide](docs/neovim.md).

For worker-state inspection and traced `require` calls in an initialized
OpenResty or compatible `ngx_lua` environment, see the
[OpenResty guide](docs/openresty.md).

Use the portable ZIP on macOS, Windows, or Linux without GNU inspection tools.
It runs with Python 3.9+ and the Lua versions listed in the
[runtime matrix](docs/platform-support.md). See
[platform support](docs/platform-support.md) for the checks available on each
system. The Linux shell launcher requires `/bin/sh`, GNU `stat` and GNU
`timeout`. GNU `head` enables bounded Lua source, bytecode and native-header
checks; GNU `readelf` adds native symbol inspection. If `head` is missing,
module selection remains visible but selected Lua source/bytecode status is
uncertain. Missing `readelf` leaves native symbol evidence unavailable.
For a selected source file, the launcher also uses the target compiler in a
bounded compile-only subprocess; it never invokes the resulting chunk. See
the [source-check guide](docs/source-analysis.md) for limits and trust details.

## Use

Pass the absolute path to the Lua interpreter you want to inspect:

```sh
require-lens --lua /absolute/path/to/lua --format json lpeg
```

Add `--redact` before sharing a report; see the [redaction guide](docs/redaction.md).

For an explicitly requested, incomplete list of literal `require` calls in a
selected source file, add `--source-dependencies`. It emits schema v2 and does
not resolve those names or execute the source. See the
[source-check guide](docs/source-analysis.md).

To also resolve the direct literal names, use `--dependency-graph`. It emits
schema v3 with a bounded one-level graph. It does not invoke custom searchers,
load modules, or prove that a located candidate will run.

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

`make bootstrap` downloads hash-pinned PUC Lua, LuaJIT, LPeg and Fennel test
sources and builds the test interpreters. Build dependencies are a C compiler,
GNU Make, curl, tar and sha256sum. The Linux shell launcher needs GNU `stat`
and `timeout`; bytecode and native header checks use GNU `head`, and native
symbol checks use GNU `readelf`. Tests need Python 3.10+.

## Source checkout targets

These development targets run from a source checkout. The Linux archive only
provides `make install` and `make uninstall`.

| Target | Purpose |
| --- | --- |
| `make bootstrap` | Fetch pinned sources and build Lua interpreters |
| `make build` | Build the standalone bundle and launcher |
| `make test` | Run unit, property, portable-archive and fast CLI tests |
| `make test-matrix` | Run all acceptance cases across pinned PUC Lua and LuaJIT builds |
| `make test-fennel` | Run the pinned Fennel integration on Lua 5.4 |
| `make test-neovim` | Test the adapter on pinned Neovim 0.12.6 and 0.13.0 releases |
| `make test-openresty` | Build signed, pinned OpenResty and test worker behavior with code cache on and off |
| `make bench LUA=/path/to/lua` | Measure Linux resolution, reporting, native inspection and tracing costs |
| `make demo` | Show a native module ABI mismatch |
| `make demo-fennel` | Run the Fennel searcher and cache demonstration |
| `make dist` | Build the Linux archive and checksums |
| `make install PREFIX=...` | Install under a chosen prefix |
| `make uninstall PREFIX=...` | Remove files owned by that install |
| `make verify-release` | Check the archive and a clean install |

## Documentation

- [Platform support](docs/platform-support.md)
- [Nix and isolated environments](docs/nix.md)
- [LuaRocks loaders and trees](docs/luarocks.md)
- [Neovim runtimepath and loader](docs/neovim.md)
- [OpenResty worker diagnostics](docs/openresty.md)
- [CI example](docs/ci.md)
- [Report schema](docs/report-schema.md)
- [Limits and Linux tool requirements](docs/limits.md)
- [Redacting reports](docs/redaction.md)
- [Live diagnostics API](docs/library-api.md)
- [Fennel searcher and cache example](docs/fennel.md)
- [Lua bytecode checks](docs/bytecode.md)
- [Lua source checks](docs/source-analysis.md)
- [Native Lua API hints](docs/abi-diagnostics.md)
- [Native dependency candidates](docs/native-dependencies.md)
- [Performance measurements](docs/performance.md)
- [Security model](docs/security.md)
- [ABI demo](docs/demo.md)
- [Testing and parser fuzz smoke](docs/testing.md)
