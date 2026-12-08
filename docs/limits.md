# Limits and budgets

## Modeling limits

Require Lens models a fresh stock command-line process. It reads the selected
interpreter's startup `package` state, with `LUA_INIT` and `LUA_INIT_5_0` to
`LUA_INIT_5_9` suppressed by the launcher. It does not run module code, a
searcher callback, `package.loadlib`, `dlopen`, `ldd` or a project
executable. A live application can have different `package.loaded`,
`package.preload`, custom searchers and startup scripts.

Selection is defined as the first readable match (`fopen(name, "r")` in stock
Lua). On Linux that can be a readable directory, which is selected and then
fails to load. A candidate that cannot be inspected before the first readable
match makes the result provisional. A candidate after the winner cannot
change it. Concurrent filesystem edits can invalidate a snapshot.

## Hard budgets

| Budget | Value | Effect |
| --- | ---: | --- |
| Module name | 255 bytes | Longer names are usage errors (exit 2). |
| Templates per stage | 256 | Later templates in that stage are not inspected. If the cutoff is before any established winner it is relevant; after a winner it is only shadow evidence. |
| Candidate path | 4096 bytes | Recorded as `uninspected`; Linux cannot open it, so it cannot be the winner. |
| Native candidate size | 64 MiB | ELF/symbol inspection is skipped and the result is `uncertain`. |
| Captured readelf output | 2 MiB | Output is truncated and symbol inspection is `uncertain`. |
| Captured stat output | 4 KiB | Classification is `uninspected`. |

A cutoff in an earlier stage, an unreadable candidate before the winner, an
unavailable `/proc/self/exe`, a failed or unparseable readelf, and a native
size/output budget are relevant limits. A cutoff only after the winner and the
non-x86-64 host note are not relevant to the selection.

## Non-execution

Candidate files are opened only for the readability probe and for at most 20
header bytes. FIFOs, sockets and device files are never opened. A FIFO with no
writer must finish promptly.

## Required external tools

GNU `stat` and GNU `readelf` are resolved only from `/usr/bin:/bin`, or from
`REQUIRE_LENS_TOOL_PATH` when deliberately set. Each is checked with
`--version`. They are invoked with `LC_ALL=C`, an option terminator and
single-quoted byte-exact arguments.
