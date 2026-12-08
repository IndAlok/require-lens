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

The GitHub Actions workflow runs the Lua test matrix and checks the portable
archive on Linux, macOS and Windows, including ARM64 runners. Version tags
publish a release after all checks pass.
