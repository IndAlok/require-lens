# Live diagnostics API

The standalone Lua library can inspect or trace the package state of an
initialized application. It is installed at
`share/require-lens/diagnostics.lua` and is also included in the portable ZIP.
Load it with `dofile` so it does not add a Require Lens module to the
application's `package.loaded` table:

```lua
local rl = dofile("/path/to/require-lens/diagnostics.lua")
local snapshot = rl.snapshot()
local probe = rl.probe_searchers("app.module", { include_messages = true })
```

## Operations

| Function | Behavior |
| --- | --- |
| `snapshot(options)` | Reads the public package table, paths, configuration, loaded and preload names and types, and searcher slots. It does not call a searcher or loader. Searcher function kind is `unknown` unless debug metadata is explicitly enabled. |
| `snapshot_context(context, options)` | Returns snapshot schema v2 with explicitly caller-supplied CWD and allowlisted Lua path environment values. It does not call `os.getenv` or read process state outside Lua tables. |
| `snapshot_json(options)` / `encode_snapshot(snapshot, options)` | Returns a deterministic JSON encoding of a cooperative snapshot, or an error. It performs no file I/O. |
| `snapshot_context_json(context, options)` | Encodes the schema v2 snapshot returned by `snapshot_context`. |
| `decode_snapshot(text, options)` | Parses bounded JSON and validates a supported snapshot v1 or v2 shape. |
| `compare_snapshot_json(left, right, options)` | Decodes and compares two exported snapshots without launching a Lua interpreter. |
| `encode_json(value, options)` / `decode_json(text, options)` | Bounded JSON codec for plain values. `rl.null` represents JSON `null`; `rl.array()` marks an empty table as a JSON array. Decoded arrays retain their array marker. |
| `compare_snapshots(left, right, options)` | Compares two snapshots from this API and reports changed fields with bounded JSON Pointer paths. Changed strings are omitted unless `include_values = true`. |
| `redact_snapshot(snapshot, { path_prefixes = {...} })` | Returns a redacted copy of a schema v2 snapshot. It does not mutate the source. |
| `describe_searchers(options)` | Returns the searcher field, contiguous reachable slots, optional Lua/C function kind and source/line metadata, the first terminating hole, unreachable numeric entries when found, and truncation status. |
| `inspect(name, options)` | Reads the named raw entries in public `package.loaded` and `package.preload`. Returns presence, type and truthiness, never the value. |
| `probe_searchers(name, options)` | Invokes searchers in order until one returns a loader, errors, or the search limit is reached. It does not invoke the returned loader. |
| `enable_searcher_trace(options)` | Wraps public searcher slots and records searcher calls and results. |
| `enable_load_trace(options)` | Also wraps returned loaders, recording their invocation and outcome. Use this when observing actual `require` calls. |
| `events()` / `trace_status()` | Returns the current trace state. Event tables are copied. |
| `disable_trace()` | Unwraps recorded slots without undoing replacements or reordering. Reports changes, including replacement of the whole package or searcher table. |
| `register_adapter(adapter)` / `unregister_adapter(id)` | Explicitly registers or removes an adapter in this process. Registration copies bounded metadata and stores callback references; it does not run callbacks. |
| `adapters()` | Returns registered adapter metadata and available operation names without running callbacks. |
| `run_adapter(id, operation, input, options)` | Runs one registered callback only when `options.allow_execution = true`; returns bounded, JSON-compatible output or an explicit error outcome. |

Options are bounded: snapshots default to 4,096 raw table entries; probes
inspect up to 256 searchers; traces record up to 4,096 events and observe
nesting to a depth of 64 per coroutine. The trace also limits estimated event storage
to 4 MiB by default (`event_byte_limit`, maximum 16 MiB; not a process memory limit). Each limit can be adjusted within a hard maximum.
Package `path` and `cpath` strings are capped at 65,536 bytes; module names
are capped at 4,096 bytes each and 1 MiB per loaded/preload table. Oversized
names are omitted and mark the snapshot as truncated. The fixed v1/v2 headers
do not enumerate LuaJIT `cdata`: such list entries are omitted, not mislabeled.
The affected list is marked truncated; `inspect(name)` still reports the exact
live type and truthiness. Event strings are capped
at 4,096 bytes. Error and miss text is omitted unless `include_messages = true`;
custom messages can contain private data.

Trace result and error events include `duration_seconds` when a usable
`os.clock` reading is available. `duration_clock` identifies the measurement
as `process-cpu`; it measures CPU time consumed by the process, not wall-clock
latency, so time spent blocked on I/O is not represented. If the captured
clock is unavailable or fails, events set `duration_available = false` and
`duration_clock = "unavailable"`; timing failure does not replace a searcher
or loader result or error. The library captures `os.clock` when loaded.

Snapshot comparison defaults to 4,096 changes and examines at most 4,096 entries
from each snapshot list. Both limits can be raised to 100,000. Its outcome is
`identical`, `different`, or `incomplete`. An incomplete result means a source
snapshot was truncated, its lists were malformed, package state was unavailable
on only one side, v2 caller context was incomplete, or a comparison bound was
reached. Snapshots must use the same schema version. Two v1 snapshots that both
report an unavailable public `package` table can compare as identical. V2
comparisons include the supplied CWD and Lua path variables. They do not compare
native loader state or adapter-specific semantics.

`snapshot()` and `snapshot_json()` remain schema v1 for compatibility. V2 context
is opt-in:

```lua
local context = {
  cwd = "/work/app",
  environment = {
    LUA_PATH = false, -- false records that this variable was absent
    LUA_CPATH = false,
    LUA_PATH_5_4 = "/work/app/?.lua",
    LUA_CPATH_5_4 = false,
  },
}
local snapshot = assert(rl.snapshot_context(context))
local encoded = assert(rl.snapshot_context_json(context))
```

Only `LUA_PATH`, `LUA_CPATH`, and their `_5_1` through `_5_5` variants are
accepted. Omitted values are `unknown`; a value of `false` means absent. Values
longer than 65,536 bytes and CWD values longer than 4,096 bytes are omitted and
marked truncated. Invalid UTF-8 is omitted and marked. `context.complete` is
true only when CWD and the variables relevant to the detected runtime's startup
path precedence are available. PUC Lua 5.2 through 5.5 use versioned variables
before generic ones; PUC Lua 5.1 and LuaJIT use the generic variables. The
snapshot reports a startup candidate, not proof of current effective paths:
`package.path` and `package.cpath` are the direct observed runtime values.
The rule follows upstream implementations: [PUC Lua 5.1
`loadlib.c`](https://www.lua.org/source/5.1/loadlib.c.html), [PUC Lua 5.2
`loadlib.c`](https://www.lua.org/source/5.2/loadlib.c.html), [PUC Lua 5.5
manual](https://www.lua.org/manual/5.5/manual.html#pdf-package.path), and
[LuaJIT `lib_package.c`](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lib_package.c).

All v2 context is marked `caller-supplied` and `verified = false`. Require Lens
does not query CWD, environment variables, or arbitrary application APIs. The
caller may provide stale or inaccurate values. Do not pass a full environment
dump; unrelated environment values are rejected.

Snapshots can be exported by the application and compared later:

```lua
local before = assert(rl.snapshot_json())
-- The application chooses where and how to store this string.
local comparison = assert(rl.compare_snapshot_json(before, other_snapshot_json))
```

To redact an exported v2 snapshot before sharing, provide the private path
prefixes that apply to the report:

```lua
local safe = assert(rl.redact_snapshot(snapshot, {
  path_prefixes = { "/home/alice", "/work/private-project" },
}))
local shareable = assert(rl.encode_snapshot(safe))
```

Path prefixes must be absolute paths. Replacements are stable, longest prefix
first, and preserve distinctions between paths. Loaded and preload module names
are replaced consistently; path-bearing text and adapter metadata are scanned
for supplied prefixes. The function does not mutate the original snapshot.
Automatic redaction cannot guarantee removal of every secret in arbitrary
adapter text. Review the result before sharing it.

The CLI can compare two saved files with
`require-lens --lua /absolute/path/to/lua --compare-snapshots left.json right.json`.
It reads regular files up to 8 MiB, suppresses `LUA_INIT*`, and runs the
selected trusted interpreter with Require Lens's own comparison helper. It
does not execute data from the snapshots, target modules, searchers or preload
loaders. It limits each input to 8 MiB, the subprocess to 10 seconds and output
to 8 MiB. The CLI omits changed string values by default; `--redact` also
replaces loaded and preload module names in difference paths and masks runtime
identity strings. Exit codes are `0` identical, `1` different, `2` invalid
input or tool error, and `3` incomplete.
The machine-readable result follows
[`require-lens-snapshot-comparison-v1.schema.json`](schemas/require-lens-snapshot-comparison-v1.schema.json).

The library does not read or write snapshot files. V1 and v2 JSON formats are
defined by [`require-lens-snapshot-v1.schema.json`](schemas/require-lens-snapshot-v1.schema.json)
and [`require-lens-snapshot-v2.schema.json`](schemas/require-lens-snapshot-v2.schema.json).
Each schema is closed; any shape change requires a new schema version. Unknown
top-level or core package fields are rejected by `decode_snapshot`. Generic
JSON object keys are sorted for deterministic output. Empty Lua tables encode
as objects; use `rl.array()` to create an empty array. Nonempty dense numeric
tables encode as arrays. JSON strings and object keys must be valid UTF-8, and cycles, sparse/mixed tables,
non-finite numbers, and inputs beyond configured bounds return errors.

`decode_json` maps JSON `null` to the identity value `rl.null`, so it remains
distinct from Lua `nil`. Adapter metadata may contain this value and snapshot
export preserves it. Snapshots are not automatically redacted: effective module
paths, module names, source paths, and adapter metadata may be sensitive.
`include_debug_metadata = true` may add source paths. Use `redact_snapshot` on
v2 data and review the result before sharing.

## Execution and limits

`snapshot` uses raw table access and reports only names, value types and
truthiness. It does not serialize module values. It observes the public
`package` table; a runtime registry table or a custom `require` function can
use different state. A snapshot is only current at the time it is taken.
Set `include_debug_metadata = true` to call the application's `debug.getinfo`
and include bounded Lua/C function classification, source and definition-line
values. This is opt-in because an application can replace `debug.getinfo` with
its own function. Source paths can identify a project or user account; omit
this option when sharing snapshots.
Stock Lua and LuaJIT stop searcher iteration at the first nil slot. Entries
after that hole are unreachable to stock `require`; the API reports the
contiguous prefix and checks for such later numeric entries within its scan
budget.

For one name, `inspect("app.module", { include_registry = true })` also calls
the application's `debug.getregistry`, if available. It reads only `_LOADED`
and `_PRELOAD`, compares table identity, and exposes no other registry entries.
Stock `require` uses the registry cache even if the public alias was reassigned.
PUC Lua 5.2–5.5 also reads preload registrations from the registry; Lua 5.1
and the pinned LuaJIT read them from the preload searcher's package environment.
Raw observations skip metatables and do not predict custom `require` behavior.
See the [module inspection schema](schemas/require-lens-module-inspection-v1.schema.json).

`probe_searchers` checks the public cache, then reads each slot immediately
before calling it. A searcher can append or remove the next slot. Callable
objects are valid searchers; a selected loader must be a function. The prefix
length and hole metadata describe the table **at entry**; `stopped_at` is
the actual terminating slot or the first slot beyond the call budget. A
numeric return can contribute a miss message in stock Lua, but only strings
are copied into the probe's optional message text.

`probe_searchers` and both trace modes run in the application process. A
custom searcher or loader can execute arbitrary code, access files, load native
libraries or start subprocesses. The API does not provide a timeout, sandbox or
process boundary. Do not probe untrusted searchers. The default static CLI operation does not invoke application searchers.

Tracing temporarily replaces function-valued slots in the public
`package.loaders` or `package.searchers` table. It does not see operations that
bypass those slots, and a later table replacement can stop observation.
Each start/result event records argument or result counts and the first 16
types, including nil positions. It does not retain payloads. Set
`include_debug_metadata = true` for callback source, kind and definition line.
Retained wrappers used in a different slot still identify the slot where they
were installed. Callable objects are not replaced; their presence marks the
trace incomplete. Newly installed slots and operations that hit the cache can
run without any searcher event. Absence of an event does not prove a cache hit.
`disable_trace` unwraps wrappers found within the initially wrapped slots,
preserving an application's new order or replacements. Process termination, crashes, nonlocal exits, or code
that deliberately retains or reinstalls wrappers can prevent restoration.
Instrumentation also uses protected calls and can affect yield behavior and
error stack details. Trace durations use process CPU time and do not estimate
wall-clock latency. It does not change the runtime's searcher order or swallow
searcher and loader errors. When the nesting limit is reached, deeper calls
continue normally but are omitted from the trace.

The API currently supports the public package-table conventions of PUC Lua
5.1–5.5 and LuaJIT 2.1. It is cooperative: the application must explicitly
load the library and enable tracing. It cannot inspect an unrelated running
process.

## Adapters

Adapters are registered by application code. Require Lens does not discover or
load adapters from a project directory. The adapter API version is `1`; an
adapter has a stable ASCII `id`, a short `label`, optional static `semantics`
and `limitations`, and one or more callbacks named `identify`, `snapshot`,
`inspect`, `enrich`, `cache` or `findings`.

```lua
local adapter = dofile("/trusted/path/my-adapter.lua")
assert(rl.register_adapter(adapter))

local metadata = rl.adapters() -- passive; callbacks are not called
local result = assert(rl.run_adapter("my-adapter", "inspect", evidence, {
  allow_execution = true,
}))
```

Each callback receives the caller's `input` value and returns one value. Adapter
callbacks are application code and can do anything allowed by the process. The
explicit `allow_execution` option is required on every call. Results and
declared metadata are copied with raw table iteration, restricted to bounded
JSON-compatible values, and rejected on cycles, invalid UTF-8, or unsupported
values. Invalid callback output returns `invalid-adapter-result` before it can
break later JSON serialization. At most
32 adapters can be registered; each metadata field is capped at 64 KiB, and a
callback result at 4 MiB. Callback errors are reported; their messages are
omitted unless `include_messages = true` because they may contain sensitive
data. This is an in-process API, not a sandbox. The static CLI never loads or
invokes these adapters. Tables in adapter metadata and results must be
string-keyed objects or dense, one-based arrays; mixed and sparse tables are
rejected.

The Fennel example at `examples/adapters/fennel_cache.lua` consumes cache and
searcher facts supplied by the application. It does not run the Fennel searcher,
read a cache, or verify the supplied claims. Its tests demonstrate that adapter
findings remain tied to their stated observation source.

The [Neovim adapter](neovim.md) and [OpenResty adapter](openresty.md) read
application-specific runtime state through cooperative APIs. They are loaded
explicitly by trusted application code and do not run during static CLI
inspection.
