# Changelog

## Unreleased

- Added cooperative snapshots and custom-searcher/load tracing for initialized
  applications.
- Added opt-in schema v2 snapshots with caller-supplied CWD and Lua path
  environment context, offline comparison, and explicit path redaction.
- Fixed snapshot export when optional debug metadata classifies Lua and C
  searchers.
- Added deterministic report redaction, a versioned JSON schema and portable
  schema packaging.
- Added pinned PUC Lua 5.1–5.5 and LuaJIT test coverage plus a Fennel searcher
  and cache example with tracked-input checks.
- Added a versioned live adapter API with explicit callback execution, bounded
  metadata/results, and a Fennel cache evidence adapter.
- Added opt-in literal `require` call evidence in report schema v2. The bounded
  lexical scan is explicitly incomplete and does not resolve or load modules.
- Added direct dependency resolution in schema v3 and an opt-in, depth-limited
  recursive graph in schema v4. Child Lua files are compile-checked without
  running their chunks; node, edge, source-scan, and depth limits are reported.
- Added a pinned Linux Nix package and development shell with store-path
  resolution and non-execution checks on x86-64 and ARM64.
- Added a cooperative LuaRocks loader adapter and a pinned two-tree fixture
  that compares manifest evidence, effective paths and traced `require` results.
- Added a cooperative Neovim adapter for runtimepath candidates, package state
  and authorized load traces, tested against Neovim 0.12.6 and 0.13.0.
- Added a cooperative `ngx_lua` worker adapter and signed-source OpenResty
  integration for code-cache on/off behavior, custom searchers and load traces.
- Clarified the `package.searchpath` comparison and Lua 5.4 source-versus-binary
  compatibility example.
- Expanded native API mismatch hints with a targeted PUC Lua 5.1–5.5 symbol
  history and compiled fixtures for removed and renamed imports. Results remain
  hypotheses when a dependency or custom runtime could provide the symbol.
- Added a bounded Linux ELF check for direct dependency candidates under
  embedded absolute and `$ORIGIN` paths. Reports distinguish candidates from
  actual loader selection and list the uninspected search mechanisms. Empty
  whole path tags are distinguished from empty search-list components; repeated
  active tags remain uncertain.
- Added a reproducible Linux benchmark harness for resolution, search paths,
  repeated checks, reports, snapshots, source-load tracing and native evidence.

## 1.0.0

First stable release. Includes Lua module search diagnostics, native module
checks, text and JSON reports, portable launchers, installers and automated
cross-platform releases.
