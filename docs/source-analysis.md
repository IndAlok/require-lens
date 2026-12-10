# Source checks

After the Lua searcher selects a regular file, Require Lens distinguishes text
from [bytecode](bytecode.md). It asks the selected interpreter to compile at
most 1 MiB of source in a separate process, with a five-second timeout. The
compiled function is discarded, never called. A syntax error blocks the
selected file; successful compilation does not prove the module will load.

The helper reads one extra byte to detect oversize input. It reports no source
excerpts. Oversize, unreadable or changed files, missing helpers, timeouts and
invalid helper responses leave the selection uncertain. The resolver compares
file identity before and after compilation. These checks detect ordinary
replacement, not changes after the last observation.

The Linux helper opens the selected path inside its timed process. Both
launchers suppress interpreter startup hooks. The portable launcher
transfers the exact bytes through a private temporary file so Windows does not
translate line endings. The interpreter and installed helpers must be trusted.
The byte and time limits are not an OS sandbox or a memory limit.

Source preambles follow the selected runtime. PUC Lua skips a first line
starting with `#` through LF; 5.2 and later also skip a UTF-8 BOM. The pinned
[LuaJIT lexer](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lj_lex.c)
recognizes a BOM, a `#!` line, and line-number directives. A plain `#` line is
not a LuaJIT shebang.

## Literal dependencies

```sh
require-lens --lua /path/to/lua --format json --source-dependencies app.entry
```

Schema v2 lists call-shaped uses of `require` in compiler-accepted source.
The scanner accepts quoted strings, long strings and string-argument calls.
It decodes escapes according to the interpreter: for instance, `"foo\046bar"`
denotes `foo.bar`. It reports physical file lines for literal arguments, not
logical line numbers assigned by LuaJIT directives. LF, CR, CRLF and LFCR count
as one newline each, as in the [Lua lexer](https://www.lua.org/source/5.4/llex.c.html).

The scanner records at most 16 calls and examines at most 200,000 tokens.
Literal names must be at most 255 bytes with nonempty dot-separated components
made of ASCII letters, digits, hyphens or underscores. Computed arguments,
unsupported names and truncation are counted separately. Source text and
unsupported names are not returned.

## Graphs

- `--dependency-graph` (v3) resolves the direct literal names in the fresh
  process without reading child source.
- `--dependency-graph-depth 1|2|3` (v4) follows literal calls breadth-first,
  compiling selected child source only when more depth remains. Limits: 32
  nodes, 64 edges and eight child-source scans. A `cycle` edge closes a path
  already found; repeated nodes do not cause repeated scans.

Neither mode invokes a searcher or module. A candidate is not proof of a
successful load. A lexical call may be conditional, unreachable or refer to a
local function named `require`. Aliases, calls through `_G`, generated code and
runtime dependencies can be missed. All three modes report incomplete
evidence; an empty graph does not establish the absence of dependencies.

Default output stays at v1. See the [report schema](report-schema.md) for
fields, scan status and graph limits.
