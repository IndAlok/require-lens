# Neovim

Require Lens has a cooperative adapter for an initialized Neovim Lua process.
It inspects Neovim's `runtimepath`, package state and searcher slots, then lists
Lua-file candidates for one module. It does not load the requested module.

## Inspect a trusted session

Load the library and adapter from trusted paths after Neovim has initialized:

```lua
local rl = dofile("/trusted/require-lens/src/diagnostics.lua")
local nvim = dofile("/trusted/require-lens/examples/adapters/neovim.lua")
assert(rl.register_adapter(nvim))

local result = assert(rl.run_adapter("neovim-runtimepath", "snapshot", {}, {
  allow_execution = true,
}))
assert(result.outcome == "ok")
print(vim.inspect(result.data))

local inspection = assert(rl.run_adapter("neovim-runtimepath", "inspect", {
  module = "my.module",
}, { allow_execution = true }))
assert(inspection.outcome == "ok")
print(vim.inspect(inspection.data))
```

For an installed copy, use `share/require-lens/diagnostics.lua` and
`share/doc/require-lens/examples/adapters/neovim.lua` under the installation
prefix. The source archive and portable ZIP also contain the adapter. Do not
pass the `nvim` executable to the standalone Require Lens launcher: Neovim is
an embedded application, not a stock Lua interpreter.

Calling `run_adapter` executes the explicitly registered adapter in the current
process. Snapshot and inspect use Neovim APIs, raw table reads and bounded data;
they do not call `require`, invoke a preload loader, enable/reset `vim.loader`,
or execute candidate files. They report loaded/preloaded names and types, not
module values. The callback is not sandboxed, and reported paths may identify
your account or project.

The adapter uses Neovim's private `nvim.api.nvim__get_runtime` API to list
runtimepath Lua candidates in Neovim's reported order. The API is also used by
Neovim's default package loader, but its leading underscores mark it private and
Neovim can change it without a compatibility guarantee. Candidate results are
bounded and are evidence of files returned by that API; they do not prove that
a later `require` succeeds. The adapter does not resolve native candidates,
`package.path` fallback, or arbitrary custom searchers. Its `candidate_order`
field distinguishes the stock Nvim loader order from the order used by an
already loaded `vim.loader`; for top-level names, the cached loader checks
`module/init.lua` before `module.lua`, while the default Nvim loader checks the
flat file first. This models the pinned loader patterns without calling
`vim.loader.find`.

The adapter checks `package.loaded["vim.loader"]` without loading it. If it is
already loaded, it reports selected implementation fields. It does not call
`vim.loader.find`: that call can consult or mutate loader indexes, and it is not
needed to report Neovim's current runtime candidates. The `enabled` and cache
path values are implementation details, not a guarantee of cache hits,
invalidation or load success. Neovim documents `vim.loader` as experimental;
its internals may change between releases.

## Trace an actual load

An authorized load trace observes the application's real `require` call and
loader invocation:

```lua
assert(rl.enable_load_trace({ include_messages = true }))
local ok, value = pcall(require, "my.module")
local stopped = rl.disable_trace()
assert(stopped.active == false and stopped.changed == 0)
if not ok then error(value, 0) end
```

This runs the real searchers and module code in the Neovim process. A searcher
or module can execute arbitrary Lua or native code, access files, start
subprocesses, or change application state. The wrapper can affect yield
behavior and error stack details. Restore is best effort if the process exits,
crashes, or application code replaces the wrapped tables or functions.
Review the [live API execution limits](library-api.md#execution-and-limits)
before tracing a session.

## Verified releases

The integration fixture was run against the official Linux x86-64 release
archives for Neovim 0.12.6 and 0.13.0. It starts clean headless processes with
user configuration disabled and temporary home/cache directories. It checks
runtimepath ordering, `module.lua` versus `module/init.lua` precedence, loaded
false values, preload registration without invocation, non-execution during
inspection, actual load traces, and the cached loader path. It verifies the
different top-level pattern order with both files present in one runtime path.
It does not execute the user's init file or plugins.

Run the pinned release checks with:

```sh
make test-neovim
```

The fixture output includes:

```text
Neovim 0.13.0 default loader integration: PASS
Neovim 0.13.0 cached loader integration: PASS
Neovim 0.12.6 default loader integration: PASS
Neovim 0.12.6 cached loader integration: PASS
```

These checks establish the adapter behavior for those release builds on Linux
x86-64. Other Neovim versions and operating systems remain unverified. Upstream
references: [Neovim Lua guide](https://neovim.io/doc/user/lua),
[`_init_packages.lua` at v0.13.0](https://github.com/neovim/neovim/blob/v0.13.0/runtime/lua/vim/_init_packages.lua),
[`loader.lua` at v0.13.0](https://github.com/neovim/neovim/blob/v0.13.0/runtime/lua/vim/loader.lua),
[Neovim 0.12.6](https://github.com/neovim/neovim/releases/tag/v0.12.6), and
[Neovim 0.13.0](https://github.com/neovim/neovim/releases/tag/v0.13.0).
