# Limits and budgets

## Modeling limits

Require Lens models a fresh stock command-line process. It reads the selected
interpreter's startup `package` state, with `LUA_INIT` and `LUA_INIT_5_0` to
`LUA_INIT_5_9` suppressed by the launcher. It does not run module code, a
searcher callback, `package.loadlib`, `dlopen`, `ldd` or a project
executable. A live application can have different `package.loaded`,
`package.preload`, custom searchers and startup scripts.

Selection follows the stock first-readable-match rule (`fopen(name, "r")` in
stock Lua). The static tool samples readability with `test -r` after checking
file type; it does not call the runtime's `fopen`. A readable Linux directory
can be selected and then fail to load. An uninspected candidate before the
first readable match makes the result provisional. A candidate after the
winner cannot change it. Concurrent filesystem edits can invalidate a
snapshot.

## Hard budgets

| Budget | Value | Effect |
| --- | ---: | --- |
| Module name | 255 bytes | Longer names are usage errors (exit 2). |
| Templates per stage | 256 | Later templates in that stage are not inspected. If the cutoff is before any established winner it is relevant; after a winner it is only shadow evidence. |
| Candidate path | 4096 bytes | The candidate stays `uninspected`; the report gives the expanded byte length instead of allocating or probing the oversized path. |
| Native candidate size | 64 MiB | ELF/symbol inspection is skipped and the result is `uncertain`. |
| Captured readelf output | 2 MiB | Output is truncated and symbol inspection is `uncertain`. |
| Parsed ELF dynamic tags | 8192 output lines, 4096 tags, 64 `DT_NEEDED` names, 16 `DT_RPATH` and 16 `DT_RUNPATH` entries, 64 KiB of strings | Additional or oversized declarations make the supplemental metadata unavailable; they do not change an established module selection. |
| Captured stat output | 4 KiB | Classification is `uninspected`. |
| Candidate readability check | 2 seconds, then a 1-second kill grace | A stalled check is `uninspected`. |
| Native header read | 3 seconds, then a 1-second kill grace | A stalled read is `uncertain`. |
| Selected Lua-file prefix | 64 bytes | Used only to identify and compare a bytecode header; failure is `uncertain`. |
| Selected Lua source | 1 MiB | Larger files are not compiled; selection remains visible and the result is `uncertain`. |
| Source compiler process | 5 seconds, 16 KiB response | A timeout or malformed response is `uncertain`; the compiled chunk is never called. |
| Source file identity | Device, inode, size, modification time and change time where provided | Compared before and after compilation; a mismatch is `uncertain`. Filesystem metadata may have weaker guarantees. |
| Tool command | 10 seconds, then a 1-second kill grace | A timed-out candidate is `uninspected`; a timed-out symbol check is `uncertain`. |

A cutoff in an earlier stage, an unreadable candidate before the winner, an
unavailable `/proc/self/exe`, a failed or unparseable readelf, and a native
size/output budget are relevant limits. A cutoff only after the winner and the
non-x86-64 host note are not relevant to the selection.

## Non-execution

The readability check uses `test -r`; Require Lens does not open candidates in
its own process after `stat`. Native header reads use bounded `head` output,
and symbol inspection uses bounded `readelf` output. Files already identified
as FIFOs, sockets or devices are not opened. A path can still change after
classification; later header and symbol checks are time bounded, but may
observe different filesystem state than the original `stat`.

For a selected regular Lua-path candidate, Require Lens reads at most 64 bytes
to distinguish a binary chunk from source and compare a supported bytecode
header. Source files up to 1 MiB are read through the bounded platform helper
and passed to the target compiler in text-only mode. The portable launcher
uses a private temporary copy to preserve source bytes across Windows pipes.
The helper discards the
compiled function; it never calls the function or passes a bytecode candidate
to a bytecode loader. See the [bytecode guide](bytecode.md) and [source
guide](source-analysis.md) for details.

## Required external tools

GNU `stat` and GNU `timeout` are required. GNU `head` and `readelf` are optional.
Without `head`, selected Lua-file bytecode/source checks and native header
checks are unavailable, so the result is uncertain when a check is relevant.
Without `readelf`, native symbol checks are unavailable. Tools are
resolved only from `/usr/bin:/bin`,
or from the absolute directories in `REQUIRE_LENS_TOOL_PATH` when deliberately
set. Relative entries are ignored. GNU `head` and `readelf` are identified
once, on first use. Tool identity comes from `--version`; the initial timeout
probe itself relies on the trusted launcher returning. Inspection commands run
through GNU `timeout`, use `LC_ALL=C`, an
option terminator and single-quoted byte-exact arguments. The selected
interpreter and any tools named in `REQUIRE_LENS_TOOL_PATH` are trusted inputs;
this is a time limit, not an OS sandbox.

The Linux backends also record direct ELF dynamic declarations when
`readelf` can parse them. `DT_NEEDED`, SONAME, RPATH/RUNPATH and `NODEFLIB` are
evidence from the selected object; they do not establish which dependency
provider the system loader will choose, whether a dependency is present, or
whether the module will load. Require Lens does not run `ldd` or recreate the
dynamic linker. The opt-in [native candidate graph](native-dependencies.md) follows bounded ELF, Mach-O and PE candidates; it does not determine actual runtime provider selection.
