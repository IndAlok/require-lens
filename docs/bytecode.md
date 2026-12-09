# Lua bytecode checks

When the selected Lua-path file begins with Lua's binary-chunk marker, Require
Lens checks a bounded header against the named interpreter. It reads at most 64
bytes and does not compile, load or execute the candidate.

For PUC Lua, the diagnostic interpreter creates a small reference dump from a
diagnostic function and compares the format header. Lua 5.1 and 5.2 headers
encode platform sizes and representations directly. Lua 5.3–5.5 also encode
numeric and instruction-size evidence; header lengths are derived from the
reference interpreter so builds such as Lua 5.4 with 32-bit integers are
handled. The upstream loaders define these checks: [PUC Lua 5.1](https://www.lua.org/source/5.1/lundump.c.html),
[5.2](https://www.lua.org/source/5.2/lundump.c.html),
[5.3](https://www.lua.org/source/5.3/lundump.c.html),
[5.4](https://www.lua.org/source/5.4/lundump.c.html), and
[5.5](https://www.lua.org/source/5.5/lundump.c.html).

LuaJIT uses its own bytecode format. The check recognizes format version 2,
rejects unknown flags, compares the FR2 mode with the running build, and checks
whether a chunk's FFI flag has a registered provider. It reads
`package.loaded.ffi` and `package.preload.ffi` as tables without invoking the
FFI loader. LuaJIT's reader accepts byte-order conversion and validates these
compatibility flags in its [format header](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lj_bcdump.h)
and [bytecode reader](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lj_bcread.c).

## Interpret the result

- An incompatible or truncated header produces a `blocked` result. The
  selected file remains visible; the target loader is expected to reject the
  header before executing the module body.
- A matching header keeps the result `located`. It establishes only that the
  inspected header matches the selected runtime. It does not validate the
  rest of the chunk, prove that the chunk is complete, or guarantee a
  successful load.
- An unreadable or incomplete prefix produces `uncertain`; it is not treated
  as source.
- A file that does not begin with the binary marker is passed to the bounded
  compile-only source check. See the [source guide](source-analysis.md).
  Execution errors and dependencies are not analyzed.

Bytecode can be generated with a different interpreter build even when both
tools report the same Lua version. Regenerate it with the exact target runtime
or ship source instead. Require Lens does not infer the compiler version from
a single header field.

The file-prefix rules follow each runtime's auxiliary loader: [PUC Lua 5.1](https://www.lua.org/source/5.1/lauxlib.c.html),
[5.2](https://www.lua.org/source/5.2/lauxlib.c.html),
[5.3](https://www.lua.org/source/5.3/lauxlib.c.html),
[5.4](https://www.lua.org/source/5.4/lauxlib.c.html), and
[5.5](https://www.lua.org/source/5.5/lauxlib.c.html). LuaJIT is checked against
its own reader rather than assumed to follow PUC Lua file-loading behavior.

The static launcher suppresses Lua startup hooks and executes its own
diagnostic code in the explicitly selected, trusted interpreter. It never
invokes the target file or a target loader. The interpreter itself is a trust
assumption; a malicious interpreter is outside this guarantee.

## Limits

The prefix budget is 64 bytes. A LuaJIT header with a chunk name too large to
fit in that prefix remains uncertain. Matching headers are not a parser or
validator for the full PUC Lua or LuaJIT bytecode body. Modified runtime builds
can have compatibility requirements beyond the fields this check observes.
The portable backend uses the same header rules and obtains the prefix through
its bounded regular-file reader. PUC Lua's file loader can skip an initial
shebang, and PUC Lua 5.2 and later also skip a UTF-8 BOM; the analyzer accounts
for those prefixes. LuaJIT's loader has different behavior, covered by the
runtime differential tests. If a shebang exceeds the prefix budget, the result
is uncertain.

The current Linux runtime matrix verifies PUC Lua 5.1.5, 5.2.4, 5.3.6, 5.4.8,
5.4.8 with 32-bit integers, 5.5.1 and the pinned LuaJIT 2.1 build. The
acceptance test compares matching chunks with successful `require()` results
and mismatched chunks with actual runtime rejection.
