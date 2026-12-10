# LuaRocks

LuaRocks adds a searcher that reads installed rock manifests and delegates
loading to the runtime's other searchers. `package.path` alone does not
describe that behavior. Require Lens includes an explicitly registered adapter
for an already-loaded `luarocks.loader`.

## Inspect a running application

Load the diagnostic library and example adapter from trusted paths after the
application has initialized LuaRocks. In a source checkout:

```lua
local rl = dofile("/trusted/require-lens/src/diagnostics.lua")
local rocks = dofile("/trusted/require-lens/examples/adapters/luarocks_loader.lua")
assert(rl.register_adapter(rocks))

local result = assert(rl.run_adapter("luarocks-loader-live", "inspect", {
  module = "my.module",
}, { allow_execution = true }))
```

After installing Require Lens, use `share/require-lens/diagnostics.lua` and
`share/doc/require-lens/examples/adapters/luarocks_loader.lua` under the chosen
installation prefix instead. The release archive contains both files.

The adapter calls the already-loaded `luarocks.loader.which(module, "l")` and
reports its manifest candidate, rock, version and loader kind. It does not load
LuaRocks or the target module. The callback may read manifests and check the
candidate file. A manifest candidate does not prove that the real searcher will
load that file. Registration and identification only inspect raw package
tables; `run_adapter` still requires explicit authorization for every
callback.

Default Require Lens inspection does not read LuaRocks configuration, rockspecs
or manifests. LuaRocks configuration and rockspecs are Lua code; do not treat
parsing them as a passive static operation.

## Trace a module load

LuaRocks 3.12.2 compares its `luarocks_loader` function with entries in the
shared searcher table when delegating. A generic trace wrapper changes that
function identity and can make LuaRocks call itself recursively. The example
adapter provides `trace_require` to preserve the identity check while the
Require Lens load trace is active:

```lua
local ok, values, trace = rocks.trace_require(rl, "my.module", {
  allow_execution = true,
  include_messages = true,
})

if ok == nil then error(values, 0) end -- trace setup or restoration failed
if not ok then error(values[1], 0) end -- require raised an error
local loaded_module = values[1]
```

This invokes the current `require`, real searchers and target loader. Module
code runs in the current process and may have arbitrary side effects. The
helper preserves all return values from `require`. On success or a reported
`require` error, it disables tracing and restores LuaRocks' public searcher
identity. If application code replaces that identity during the trace, the
helper returns a restoration error and leaves the changed application state for
the caller to inspect. It refuses tracing when debug upvalue metadata is
unavailable or LuaRocks captured a different searcher table. Process termination
or a crash prevents cleanup.

## Conflicting trees

LuaRocks 3.12.2 was tested with two local trees that each contain a rock
providing `rl_conflict`: version `1.0-1` in `old-tree` and `2.0-1` in
`new-tree`. With no earlier matching file in the isolated fixture, the first
configured tree supplies the result from `package.searchpath`. The loader's
manifest lookup can report the newer version while the delegated runtime
searcher loads the first path candidate:

```text
LuaRocks 3.12.2 two-tree loader and trace: PASS (Lua 5.4)
  tree order: old, new
  package.path=old
  manifest=lens-fixture 2.0-1
  require=old; traced LuaRocks delegation
  tree order: new, old
  package.path=new
  manifest=lens-fixture 2.0-1
  require=new; traced LuaRocks delegation
```

The fixture installs only local rockspecs, uses temporary trees and makes no
network requests. Run it with a Lua 5.4 interpreter, LuaRocks 3.12.2 and the
LuaRocks module directory:

```sh
python3 tests/luarocks/test_luarocks.py \
  --lua /path/to/lua \
  --luarocks /path/to/luarocks \
  --luarocks-share /path/to/share/lua/5.4
```

Remove the duplicate installation or configure the intended tree first, then
verify the application's effective `package.path` and trace the load again.
LuaRocks documents runtime tree ordering and the executable Lua configuration
format in its [configuration reference](https://github.com/luarocks/luarocks/blob/v3.12.2/docs/config_file_format.md).
The adapter is based on the pinned
[LuaRocks 3.12.2 loader](https://github.com/luarocks/luarocks/blob/v3.12.2/src/luarocks/loader.lua).
