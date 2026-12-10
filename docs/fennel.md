# Fennel integration

Require Lens does not run Fennel searchers during static inspection. The
integration here is an opt-in example for an application that already uses
Fennel. It uses the public `searchModule`, `compileString`, `loadCode` and
`makeSearcher` APIs from the pinned Fennel 1.6.1 release. See the [Fennel
API](https://github.com/bakpakin/Fennel/blob/1.6.1/api.md) and the [pinned
upstream source](https://git.sr.ht/~technomancy/fennel/tree/9af5e47fa7ddea806544d15507412ddc51bd046d).

## Run the fixture

From a source checkout:

```sh
make bootstrap
make test-fennel
make demo-fennel
```

`make test-fennel` verifies the upstream searcher, actual Require Lens searcher
and loader trace, successful `.fnl` compilation, bytecode cache miss and hit,
compiler-option invalidation, corrupt cache recovery, compile errors and
Fennel macro-cache behavior. It also changes source during compilation,
rejects sparse dependency lists and verifies separate runtime build contexts.
`make test-matrix` repeats this fixture on the pinned Lua 5.1–5.5, Lua 5.4
int32 and LuaJIT builds. The tests use temporary source and cache directories.

The source-checkout-only `make demo-fennel` target prints the observed searcher
and cache sequence. The output was captured from the fixture:

```text
  stock Fennel searcher: loaded demo.baseline
  custom searcher #3: compiled demo.cacheable -> 6
  second require: cache hit -> 6
  changed macro with old macro cached: bypass -> 6
  after clearing Fennel macro cache: recompiled -> 9
fennel integration: PASS Lua 5.4 / 1.6.1
```

## Reference cache searcher

`examples/fennel/cache_searcher.lua` is included in source and release packages.
It is a small example, not a general Fennel cache manager; the Fennel compiler
itself remains an application dependency.
It returns a loader from its searcher and compiles only when the application
invokes that loader. It records cache events in `instance.events`.
Register it explicitly in the trusted application:

```lua
local fennel = require("fennel")
local factory = dofile("/path/to/require-lens/examples/fennel/cache_searcher.lua")
local cache = factory.new({
  fennel = fennel,
  path = "./fnl/?.fnl;./fnl/?/init.fnl",
  cache_dir = "/private/application-cache/fennel",
  cache_context = "application-lua-build-id",
  compiler_options = { correlate = false, useMetadata = false },
  tracked_dependencies = {
    ["app.view"] = {
      { path = "./fnl/app/macros.fnl", macro_module = "app.macros" },
    },
  },
})
table.insert(package.searchers or package.loaders, 3, cache.searcher)
```

The cache directory must already exist and be writable. Dependency entries can
be plain file paths or `{ path = ..., macro_module = ... }` records. Macro
records let the example compare tracked file contents with Fennel's public
`macroLoaded` table. If an unobserved macro is already loaded, or its source
changed while the old macro remains loaded, the example bypasses cache reads
and writes. It does not clear Fennel's macro cache or change application
semantics. Clear or reload the macro through the application's own policy
before expecting new macro definitions to take effect.

Cache keys include the Fennel source and tracked dependency contents, their
paths, module name, Fennel version, runtime metadata, the runtime's bytecode
format header, `cache_context` and scalar compiler options. Lua reports no
universal build identifier for custom or patched runtimes; set `cache_context`
to the application's runtime build ID when such differences matter. A change
to this string invalidates that runtime's cached artifacts. Untracked includes,
dynamically selected macro dependencies, custom
macro searchers, mutable macro functions and other external compiler inputs
cannot be inferred. Declare those inputs or do not use this cache example.
Files are bounded to 1 MiB each, and at most 16 dependency files are tracked.

Per instance, `event_limit` keeps the latest 256 events by default. `events_dropped`
counts discarded entries (up to one billion); `events_truncated` marks an
incomplete history. Event string fields are capped at 4 KiB. The module
fingerprint history and macro provenance history each retain at most 64
entries and 8 MiB of key and signature bytes. Set `history_limit` or
`history_bytes` to lower those caps, including to zero. `history_truncated`
means evidence was discarded. Evicting a module fingerprint loses change
notices, not the on-disk fingerprint check. An already-loaded macro whose
provenance was discarded forces a compile without cache reads or writes.

Artifacts are runtime-specific Lua bytecode. A read error discards partial
input. A cache body without the target binary signature is discarded before
it reaches Lua's loader. These checks do not validate bytecode instructions.
The example uses a content key
only for the filename and compares the full fingerprint stored in each record
before accepting a hit. It stages writes in the cache directory and renames
the completed file. Use a private cache directory: records contain source and
dependency fingerprints, and this simple example does not defend against a
malicious process that can replace files in the cache directory. Atomic
replacement behavior also depends on the host filesystem and operating system.
The format identity follows the pinned [PUC Lua dump implementation](https://www.lua.org/source/5.4/ldump.c.html)
and [LuaJIT dump implementation](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lj_bcwrite.c).

## What the trace proves

The integration fixture enables Require Lens load tracing around an actual
`require`. It verifies which searcher returned the loader and that the loader
ran. The reference searcher separately emits compile and cache events. These
are cooperative observations from this fixture, not evidence that static
inspection can discover arbitrary compilation caches. A third-party searcher
may use different APIs, hide dependencies, invoke subprocesses or perform work
that Lua-level wrapping cannot observe.

The default CLI still does not invoke Fennel, compile Fennel, run macros, load
modules or inspect cache files. Tracing and using the reference searcher run
application-controlled code and have the same trust requirements as the
application itself.
