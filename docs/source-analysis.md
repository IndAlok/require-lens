# Lua source checks

For an established Lua-path selection, Require Lens checks source syntax with
the selected target interpreter's compiler. It compiles at most 1 MiB in a
separate process, under a five-second timeout, and discards the compiled
function without calling it. One extra byte is read only to detect an oversized
file. The helper accepts text only; bytecode is handled
by the bounded header check described in the [bytecode guide](bytecode.md).

A syntax error is a blocker for the observed source file. An accepted chunk
means only that the target compiler parsed it. Neither result checks runtime
errors, required modules, computed module names, or code reached only when the
chunk runs. The report never includes compiler excerpts or source contents.

The launcher suppresses Lua startup-hook variables for its diagnostic and
compiler processes. The selected interpreter and Require Lens installation
are trusted inputs. Parsing runs in a subprocess with a time limit, but this
is not an OS sandbox or a memory limit; a hostile interpreter is outside the
static-mode guarantee.

## Limits and uncertainty

The source budget is 1 MiB. Larger files, a missing compiler helper, a timed-out
compiler, an unreadable file, a file that changes size or type, and malformed
helper output produce an uncertain result while preserving the selected path.
The resolver records file identity metadata and compares it before and after
compilation. This detects ordinary same-size edits and path replacement during
the check; R20 exercises both timing windows. Path-based inspection is not
atomic, and a change after the final check or weaker filesystem metadata can
still invalidate the observation. The report is a snapshot, not a guarantee
about a later `require()` call.

Source handling follows the target loader's BOM and shebang behavior. Lua 5.1
does not skip a UTF-8 BOM; PUC Lua 5.2 and later and the tested LuaJIT build
do. Differential tests compare the compile result against real `require()` on
the pinned local runtimes. Modified runtimes can differ.

The Linux shell launcher uses GNU `head` and GNU `timeout` for bounded source
input and compiler execution. The portable launcher reads the file with a
bounded Python reader, writes those bytes to a private temporary directory,
and passes the temporary file to the target interpreter in binary mode. The
temporary directory is removed when the compile-only process ends. This avoids
Windows text-mode conversion of CRLF while keeping the helper's input byte
count exact. When the helper, interpreter, or platform mechanism is unavailable,
Require Lens reports uncertainty instead of claiming the source is valid.

## Literal `require` evidence

Use `--source-dependencies` to request a bounded lexical scan of the selected,
compiler-accepted source file:

```sh
require-lens --lua /path/to/lua --format json --source-dependencies app.entry
```

This opt-in operation emits report schema v2. It lists direct `require`
call-shaped expressions whose first argument is a simple literal module name,
with source line numbers. It handles quoted and long strings, comments and
Lua's string-argument call form. It does not resolve those names against
`package.path`, build a dependency graph, or execute any dependency.

To also resolve the direct literal names, use `--dependency-graph`:

```sh
require-lens --lua /path/to/lua --format json --dependency-graph app.entry
```

This emits schema v3 with a bounded one-level graph. It resolves direct names
against the same fresh-stock package state but does not inspect child source,
recurse, invoke custom searchers, or load a module. A located candidate is not
proof that it will load. Conditional calls, local shadowing of `require`,
computed names, aliases, and all transitive behavior can make the graph
incomplete. The graph always declares itself incomplete. See the
[report schema](report-schema.md) for field and status meanings.

For bounded transitive evidence, use `--dependency-graph-depth 1`, `2`, or `3`.
This emits schema v4 and compile-checks selected child Lua source before
scanning it. The chunks are discarded without invocation. The mode retains the
same static limitations and applies fixed node, edge, source-scan, and depth
budgets; custom searchers are not called.

The scan is lexical evidence, not an AST. It can include a call that is
conditional or whose `require` name is locally shadowed. It can miss aliases,
calls through `_G`, parenthesized function expressions, generated code and
runtime-computed names. `complete` is always `false`; dynamic calls, unsupported
literal names, and result-limit truncation are reported separately. A report
with no literal calls does not establish that the module has no dependencies.

The scanner runs only after the selected source compiles successfully. When the
source is syntax-rejected, oversized, changed, or unavailable, schema v2 marks
the analysis `unavailable`; when no source candidate was selected, it marks it
`not_applicable`. Schema v1 remains the default and unchanged unless an opt-in
evidence flag is supplied. See the [report schema](report-schema.md) for all
versions and the meaning of `located`, `blocked`, and `uncertain`.
