# Platform support

The portable launcher requires Python 3.9+ and supports PUC Lua 5.1–5.5 and
LuaJIT 2.1. Full LuaJIT integration is verified on Linux x86-64; LuaJIT is not
currently covered on macOS, Windows or ARM64. Linux also has a shell launcher
with deeper ELF inspection.

The Linux shell launcher requires `/bin/sh`, GNU `stat` and GNU `timeout`.
GNU `head` enables bounded Lua source compilation, bytecode checks and native
header checks; GNU `readelf` adds native symbol checks. Both are optional.
Without `head`, module selection is still reported, but source and bytecode
checks are uncertain when relevant. Without `readelf`, native symbol evidence
is unavailable. The portable launcher uses a bounded Python regular-file read
for source checks and does not require GNU tools.

| Environment | Entry point | Verified capability |
| --- | --- | --- |
| Linux x86-64 | Shell or portable Python | The shell launcher checks ELF identity, entry points, Lua C API imports, and direct `DT_NEEDED`, `DT_SONAME`, `DT_RPATH`, `DT_RUNPATH` and `DT_FLAGS_1` declarations with GNU `readelf`. It does not resolve the dependency graph. |
| Linux ARM64 | Portable Python | Identifies ELF files; export and import checks are unavailable. |
| Nix on Linux x86-64 and ARM64 | Pinned Nix package with shell launcher | Uses pinned GNU inspection tools through `REQUIRE_LENS_TOOL_PATH`; pass the intended Lua interpreter explicitly. CI checks install, a source dependency graph, non-execution, and LuaRocks 3.12.2 two-tree tracing with Lua 5.4 on both architectures; it does not certify native inspection parity on ARM64. |
| Neovim 0.12.6 and 0.13.0 on Linux x86-64 | Cooperative in-process adapter | Clean headless integration checks runtimepath candidates, package state, `module.lua` versus `init.lua` order, default/cached loader traces, and explicit non-execution during inspection. Other Neovim versions and operating systems are unverified. |
| OpenResty 1.31.9.1 on Linux x86-64 | Cooperative `ngx_lua` worker adapter | Builds the signed, checksum-pinned upstream source and checks snapshots, shadowing, non-execution, actual searcher/load traces, and worker behavior with `lua_code_cache` on and off. Other releases, platforms, and production configurations are unverified. |
| macOS x64 and ARM64 | Portable Python | Checks Mach-O architecture and file type; inspects symbols with `/usr/bin/nm`. |
| Windows x64 and ARM64 | Portable Python | Checks PE architecture and DLL type; inspects symbols when LLVM is installed. |

## CI coverage

| Coverage | Runtimes and systems | Depth |
| --- | --- | --- |
| Full Linux suite | PUC Lua 5.1.5, 5.2.4, 5.3.6, 5.4.8, 5.4.8 int32, 5.5.1; LuaJIT 2.1 at commit `b82d612` | Unit, property, differential, CLI, native fixture, security and release-install tests |
| Portable platform matrix | Linux x64, Linux ARM64, macOS x64/ARM64, Windows x64/ARM64 | Builds PUC Lua and runs the portable archive's real-load, shadowing, init-hook, miss and native checks |
| Portable runtime matrix | PUC Lua 5.1.5–5.5.1 on Linux x64 | Runs the extracted archive against each runtime |
| Python compatibility | Python 3.9 and 3.14 on Linux x64 | Syntax, archive-extraction tests and a portable archive smoke test |
| Nix package and LuaRocks fixture | Linux x86-64 and ARM64 with locked nixpkgs | Builds, installs to the store, verifies static non-execution, and traces a controlled LuaRocks 3.12.2 two-tree load under Lua 5.4 |
| Neovim integration | Linux x86-64, Neovim 0.12.6 and 0.13.0 | Clean headless default and `vim.loader` fixture; no user config or plugins |
| OpenResty integration | Linux x86-64, OpenResty 1.31.9.1 | Signed source build; isolated HTTP worker fixture with `lua_code_cache` on and off |

The Linux x64 suite is the only full acceptance suite. It includes
bytecode-header and compile-only source differential checks for all seven
pinned local runtimes. Other
operating systems and architectures receive portable-launcher smoke coverage;
those jobs do not establish full native-loader parity. Windows native symbol inspection depends
on the runner's LLVM tools, while Linux ARM64 portable inspection reports ELF
symbol availability as unknown. GitHub-hosted job results are authoritative;
the matrix above describes configured coverage, not proof that an unrun job
passed. The Nix jobs verify the package, one static store-path fixture and the
controlled LuaRocks integration, not the full acceptance suite or NixOS system
integration.

Both launchers apply the bounded Lua bytecode-header and source syntax checks.
The seven-runtime differential suite verifies PUC Lua and LuaJIT on Linux
x86-64; each portable platform job runs bytecode and source smoke cases with
its representative PUC Lua version.

Unknown or unavailable native evidence is reported as uncertain.
