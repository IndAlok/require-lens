# OpenResty

Require Lens includes a cooperative adapter for an initialized `ngx_lua`
worker. It reports the worker's LuaJIT identity, effective `package.path` and
`package.cpath`, searcher slots, and bounded names and value types from
`package.loaded` and `package.preload`.
Invalid UTF-8 paths and runtime strings are omitted with explicit flags, and
non-UTF-8 module names are counted as truncated evidence so JSON export stays
valid. Truncated paths end at a complete UTF-8 boundary.

Load the API and adapter from trusted paths after the application has
initialized:

```lua
local prefix = "/trusted/require-lens"
local rl = dofile(prefix .. "/share/require-lens/diagnostics.lua")
local adapter = dofile(prefix
  .. "/share/doc/require-lens/examples/adapters/openresty.lua")
assert(rl.register_adapter(adapter))

local result, err = rl.run_adapter("openresty-ngx-lua", "snapshot", {}, {
  allow_execution = true,
})
assert(result, err)
assert(result.outcome == "ok", result.error or result.outcome)
```

The callback uses raw table reads and does not call `require`, preload loaders,
custom searchers, or target modules. Adapter callbacks still execute in the
application process, so load only trusted adapter code. The snapshot describes
the current worker VM. It does not inspect the master process or other workers,
resolve candidates, or prove that a module will load.

For application-specific behavior, explicitly enable the library's load trace
around the real `require` call:

```lua
assert(rl.enable_load_trace({ include_messages = true }))
local ok, value = pcall(require, "app.module")
local trace = rl.disable_trace()
```

This runs the application's actual searchers and may execute Lua code, compile
source, load native libraries, run constructors, access files, or start
subprocesses. A trace records only behavior visible to the Require Lens Lua
instrumentation; it does not capture every filesystem or native-loader call.
Do not expose a diagnostic endpoint publicly: paths and custom searcher
messages can reveal deployment details.

## OpenResty behavior

Configure `lua_package_path` and `lua_package_cpath` in the relevant Nginx
context, then inspect the effective package strings inside the worker. They
include runtime values after OpenResty has initialized its Lua environment.
Custom searchers may add behavior that those strings do not describe.

`lua_code_cache on` reuses worker Lua state across requests. With it off,
request chunks are reloaded and application modules may be loaded again. The
adapter reports neither setting; it cannot infer the OpenResty distribution
release from public `ngx_lua` fields. Use the exact `openresty -V` output when
the distribution build itself matters. `ngx.config.prefix` is a function, so
the adapter does not call it.

The adapter identifies an `ngx_lua` environment, including compatible builds;
it does not claim every such environment came from the OpenResty distribution.
It does not inspect arbitrary Nginx configuration files or infer directives
that are not reflected in the running Lua state.

## Verification

Run:

```sh
make test-openresty
```

The script downloads OpenResty 1.31.9.1, verifies the archive SHA-256 and
detached signature using the pinned release-key fingerprint
`25451EB088460026195BD62CB550E09EA0E98066`, builds it in a temporary
directory, then runs isolated HTTP-worker fixtures with `lua_code_cache` both
on and off. The fixtures cover effective path order, a shadowed module,
non-execution during snapshots, preload and custom-searcher non-invocation,
searcher and loader tracing, module caching, and cleanup after the test.

Captured output from the Linux x86-64 run against the signed OpenResty 1.31.9.1
source release:

```text
OpenResty 1.31.9.1 lua_code_cache on integration: PASS
OpenResty 1.31.9.1 lua_code_cache off integration: PASS
test-openresty: PASS
```

CI runs the same source build and fixture on Ubuntu x86-64 and requires that
job before producing release artifacts. Other OpenResty releases, platforms,
TLS configurations, worker models, and production application configurations
are not covered by this fixture.

References: [OpenResty downloads](https://openresty.org/en/download.html),
[installation guide](https://openresty.org/en/installation.html),
[ngx_lua `lua_package_path`](https://github.com/openresty/lua-nginx-module#lua_package_path),
and [ngx_lua `lua_code_cache`](https://github.com/openresty/lua-nginx-module#lua_code_cache).
