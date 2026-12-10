# Bytecode checks

Require Lens reads at most 64 bytes from a selected Lua-path file. It compares
the header with a reference dump produced by the selected interpreter. It
never loads, compiles or executes the candidate bytecode.

- **Blocked:** the observed header is incompatible or truncated, or the file
  ends at the header with no body.
- **Located:** the checked header fields match. The chunk body has not been
  validated; it may be incomplete, malformed or incompatible.
- **Uncertain:** the prefix, runtime reference or relevant capability is
  unavailable, or a preamble or LuaJIT chunk name exceeds the inspection
  budget. A missing payload byte at the prefix boundary is not treated as
  source.

A text file goes to the [compile-only source check](source-analysis.md).
Both checks assume a trusted diagnostic installation and interpreter.

## PUC Lua

The format comparison uses the target runtime's actual field widths and
representations, including 32-bit integer builds. Header layouts differ
between [5.1](https://www.lua.org/source/5.1/lundump.c.html),
[5.2](https://www.lua.org/source/5.2/lundump.c.html),
[5.3](https://www.lua.org/source/5.3/lundump.c.html),
[5.4](https://www.lua.org/source/5.4/lundump.c.html) and
[5.5](https://www.lua.org/source/5.5/lundump.c.html).
The [5.1 file loader](https://www.lua.org/source/5.1/lauxlib.c.html) permits an
initial interpreter line. [5.2 and later](https://www.lua.org/source/5.2/lauxlib.c.html)
also permit a UTF-8 BOM. Regenerate mismatching bytecode with the target
interpreter and build, or ship source.

## LuaJIT

The pinned LuaJIT 2.1 reader expects format 2, accepts byte-order conversion,
rejects unknown flags and checks FR2 frame layout. A binary chunk after a
shebang or BOM is rejected. For an FFI-marked chunk the diagnostic observes
FFI registration without invoking it. Missing registration does **not** prove
FFI is disabled: the reader initializes the built-in FFI directly when
available. See the pinned [format](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lj_bcdump.h),
[reader](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lj_bcread.c)
and [FFI initialization](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lj_ctype.h).

Acceptance case R19 compares diagnostic results with real loaders on the
pinned Linux runtimes. Modified runtimes may differ; no header comparison
certifies an arbitrary bytecode file as safe.
