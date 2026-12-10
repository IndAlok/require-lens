# Require Lens

Require Lens shows which file a Lua interpreter would select for `require` and why
that file might still fail to load. The default command does not load the module.

```sh
require-lens --lua /path/to/lua lpeg
```

Use the interpreter, working directory and module paths of the failing program. If the
program changes its paths or installs its own searchers,
[inspect it from inside the process](docs/library-api.md) instead.

## A file on the path can still be the wrong file

In the [LPeg demo](docs/demo.md), Lua 5.4 finds a shared library built for Lua 5.3.
Calling `require("lpeg")` fails with `undefined symbol: lua_newuserdata`. The static
report shows which copy won the search:

```text
Candidates (search order):
  1. [lua] ./empty/lpeg.lua (missing)
  2. [c] ./modules/5.3.6/lpeg.so (selected)
```

That binary imports `lua_newuserdata`; standard Lua 5.4 exports `lua_newuserdatauv`
instead. Require Lens recommends rebuilding LPeg against the interpreter’s headers. It
reports a **likely** mismatch (exit 3), not a proven load failure: another library
could supply the symbol. Run `make bootstrap` and `make demo` in a Linux checkout to
compare the failing and working builds.

## Install

Download the Linux tarball or portable ZIP and `SHA256SUMS` from the
[matching release](https://github.com/IndAlok/require-lens/releases). For the
[v2.0.0 release](https://github.com/IndAlok/require-lens/releases/tag/v2.0.0), install
the Linux archive as follows:

```sh
sha256sum --ignore-missing -c SHA256SUMS
tar -xf require-lens-2.0.0.tar.gz
cd require-lens-2.0.0
make install PREFIX="$HOME/.local"
```

Add `$HOME/.local/bin` to `PATH`. To uninstall, run
`make uninstall PREFIX="$HOME/.local"` from the same directory. When using an older
release, follow the README in its archive.

**Portable ZIP:** Extract it and run
`python3 bin/require-lens.py --lua /path/to/lua lpeg` from its top directory. On
Windows use `py -3` in place of `python3`. You need Python 3.9+ and a Lua interpreter,
not a C compiler.

**From a Linux checkout:**

```sh
LUA=/path/to/lua make build
bin/require-lens --lua /path/to/lua lpeg
```

You can also use the [Nix package](docs/nix.md) on Linux or install just the
in-process API with [LuaRocks](docs/luarocks.md).

## Choose a diagnostic

| Question | What to use |
| --- | --- |
| Which candidate wins, and what does it shadow? | [Static inspection](docs/limits.md) models a fresh stock interpreter with Lua startup hooks disabled. Add `--format json` for a machine-readable report. |
| Why does a native module fail after Lua finds it? | [ABI checks](docs/abi-diagnostics.md) inspect the selected file. [`--native-dependencies`](docs/native-dependencies.md) follows a bounded set of ELF, Mach-O or PE dependency candidates. It can also identify forwarded Lua exports in a Windows DLL. Neither check establishes what the OS loaded. |
| Which modules does this Lua source refer to? | [Source analysis](docs/source-analysis.md) finds literal `require` calls and can follow them to a bounded depth. Computed names and runtime control flow are outside the graph. |
| Why does the same module resolve differently in two runs? | Capture [snapshots](docs/library-api.md) in each environment, then [compare them offline](docs/report-schema.md). |
| What did a custom searcher or loader actually do? | Use a [probe or load trace](docs/observed-modes.md) with trusted code. Probing calls searchers; tracing calls `require`. The CLI starts a new interpreter, not a debugger attached to a running application. |

For a plain file lookup,
[`package.searchpath`](https://www.lua.org/manual/5.4/manual.html#pdf-package.searchpath)
may be all you need. In a static Require Lens report, exit 0 means **located**, not
loaded; 1 means blocked, 2 is a usage or tool error, and 3 means uncertain.
[Review redacted reports](docs/redaction.md) before sharing them.

## Support and guides

The full Linux x86-64 suite covers PUC Lua 5.1–5.5 and LuaJIT 2.1. The portable
launcher also targets macOS and Windows. During a supervised probe or trace, Linux
limits memory per process; Windows uses a Job Object; macOS does not enforce a
memory cap. See [platform support](docs/platform-support.md) for the limits on
each host and the [CI run for your revision](https://github.com/IndAlok/require-lens/actions)
for the tests that passed.

- **Application loaders:** [Fennel and caches](docs/fennel.md), [LuaRocks trees](docs/luarocks.md), [Neovim](docs/neovim.md), [OpenResty workers](docs/openresty.md).
- **Using reports:** [troubleshooting](docs/troubleshooting.md), [bytecode headers](docs/bytecode.md), [CI checks](docs/ci.md), [report schemas](docs/report-schema.md).
- **Development:** [contributing](CONTRIBUTING.md), [tests and fixtures](docs/testing.md), [benchmarks](docs/performance.md), [security model](docs/security.md), [private reporting](SECURITY.md).
