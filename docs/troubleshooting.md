# Troubleshooting a module load

**The file is on the path. Why doesn't the application use it?**
A path search checks one list of templates. A truthy `package.loaded[name]`,
a registered preload loader or an earlier searcher may win first. Compare the
application's [snapshot](library-api.md) with the command-line process. A
registration or cached value alone does not identify the file that created it.

**Why does the static report disagree with my editor or server?**
A fresh interpreter does not inherit Neovim's runtime path, an OpenResty
worker's package state, or a Fennel searcher's cache. Run the relevant
[Neovim](neovim.md), [OpenResty](openresty.md) or [Fennel](fennel.md)
diagnostics inside that application. Prefer a passive snapshot first. If you
need to identify which callback returned a loader, use an authorized
[probe or trace](observed-modes.md) in a disposable instance.

**What ran during the diagnostic?**
Default inspection uses the trusted interpreter and helper tools. It does not
invoke the target module. A probe calls searchers, which may read files or
open native libraries; a load trace also asks the runtime to load the module.
An OS file tracer can show which paths a real process opened, but not why a
Lua searcher selected a loader. Use OS tracing only for code you would run.
See the [security model](security.md).

**Why does the same module work in one shell or interpreter and not another?**
Compare the absolute interpreter paths, working directories, effective
`package.path` and `package.cpath`. A versioned Lua path variable can differ
from its unversioned counterpart. Check the [LuaRocks tree order](luarocks.md)
or run inside the same [Nix environment](nix.md). LuaJIT 2.1 is not PUC Lua
5.1: its bytecode and build options differ. Compare the runtime reported by
each process, not the name of the executable.

**Does a matching architecture or symbol prove the module is compatible?**
No. Headers, compiler macros and build options need not leave a unique
signature in a binary. A missing import or incompatible file format is useful
evidence; an exported entry point does not establish that all dependencies
will load. Inspect the [native report](native-dependencies.md) or compare it
with platform tools such as `readelf` and `nm`. Rebuild against the intended
runtime, then verify an actual load in a trusted test process.

**What should I do with an uncertain result?**
Read the first unresolved stage. An unknown candidate before the winner can
change selection; an unknown native dependency concerns a file already
selected. Check the reported tool or budget, collect the missing evidence and
rerun. A partial report is not a reason to declare a successful load.
