# CI

Use [`examples/ci/check-module.sh`](../examples/ci/check-module.sh) to check
modules in a staged install tree and save one JSON report per module:

```sh
LUA_BIN=/opt/lua54/bin/lua
STAGED_TREE=/tmp/staged
MODULES="lpeg demo.core"
ARTIFACT_DIR=require-lens-reports
export LUA_BIN STAGED_TREE MODULES ARTIFACT_DIR
./examples/ci/check-module.sh
```

Exit `0` means the static checks passed, `1` a failure was found, `2` the
diagnostic could not run, and `3` needs review. Set `FAIL_ON_UNCERTAIN=1` to
fail on exit `3`.

The workflow runs five required checks before building release artifacts:

- Workflow and shell lint, Python syntax checks and archive-extraction tests.
- Portable-launcher tests on Python 3.9 and 3.14.
- The full acceptance suite on Linux x86-64 with PUC Lua 5.1–5.5, the Lua 5.4
  int32 build and pinned LuaJIT 2.1. The suite includes the live diagnostics
  API and pinned Fennel 1.6.1 integrations, and verifies source and release
  installs. R19 checks matching, mismatched and prefixed bytecode against real
  `require()` behavior; R20 compares source compilation and BOM/shebang
  behavior against real `require()`. R21 checks optional literal dependency
  evidence against both launchers without invoking module chunks. It also runs
  the Linux performance suite on Lua 5.4.8 and uploads JSON results, including
  comparison with the tagged v1.0.0 source when compatible.
- Portable archive smoke tests on Linux x64/ARM64, macOS x64/ARM64 and Windows
  x64/ARM64, using a representative Lua version on each platform.
- Draft 2020-12 schema checks against actual v1, v2, v3 and v4 JSON emitted by both
  launchers, and cooperative snapshot, adapter, searcher-trace, and load-trace
  behavior from the packaged diagnostics library on each configured runtime.
  Cases include redacted reports, invalid-byte paths, source dependencies,
  graph evidence, and rejection of malformed documents. The validator and its
  transitive dependencies are hash-pinned in `tests/schema-requirements.txt`.

The non-Linux and ARM64 jobs are smoke coverage, not the full acceptance suite.
See [platform support](platform-support.md) for the exact matrix and its limits.
The release job checks deterministic archives and a clean install. Publishing
requires a matching annotated version tag, a commit signature verified by GitHub,
and success in every required job. Tag notes become the GitHub release notes.
