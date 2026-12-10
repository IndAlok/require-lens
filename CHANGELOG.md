# Changelog

## 2.0.0

- Extended runtime coverage to PUC Lua 5.1–5.5 and LuaJIT 2.1, including a
  32-bit-integer build of Lua 5.4.
- Added compile-only Lua source checks, bytecode header comparisons and a bounded
  graph of literal `require` calls. A lexical reference does not establish that the
  module ran.
- Added native dependency reports: bounded ELF provider candidates and symbol
  evidence, plus bounded Mach-O and PE dependency candidates. Expanded C API
  mismatch hints across Lua versions.
- Added package snapshots and offline comparison. A cooperative Lua API can inspect
  an initialized application or trace its searchers and loaders. Integrations cover
  Fennel caches, LuaRocks trees, Neovim and OpenResty workers.
- Added static batch reports and supervised CLI commands for snapshots, runtime checks,
  searcher probes and load traces. Running a startup script, calling searchers or
  loading the target requires explicit opt-in.
- Added a Linux Nix package and a versioned LuaRocks rockspec for the Lua API.
  Release archives now use an explicit file inventory, and the Linux uninstaller
  preserves locally modified files.

## 1.0.0

First stable release. Includes Lua module search diagnostics, native module
checks, text and JSON reports, portable launchers, installers and automated
cross-platform releases.
