# Inspect a runtime

Use the static command first. It models stock resolution; four C functions in the searcher table do not prove they have the stock identities or order. Use the following commands when a project installs its own searchers or changes its paths.

    require-lens --lua /usr/bin/lua --doctor
    require-lens --lua /usr/bin/lua --snapshot > before.json
    require-lens --lua /usr/bin/lua --snapshot --startup ./bootstrap.lua > after.json
    require-lens --lua /usr/bin/lua --compare-snapshots before.json after.json
    require-lens --lua /usr/bin/lua --probe-searchers --startup ./bootstrap.lua app.router
    require-lens --lua /usr/bin/lua --trace-load --startup ./bootstrap.lua app.router

Each observation starts a new standalone interpreter in the current directory. It does not attach to an application. The launcher disables Lua init hooks; it keeps module paths. Only pass trusted code and a trusted interpreter. With no startup file, snapshot and doctor do not call searchers or loaders. Doctor checks the public package table, not native ABI compatibility.

- **Snapshot** records public runtime and package metadata as [snapshot v2](schemas/require-lens-snapshot-v2.schema.json). JSON is the default; use `--format text` for a summary. A fresh snapshot includes the starting directory and allowlisted Lua path variables. After an explicit startup file those context fields are unknown: arbitrary startup code may have changed them. Raw snapshots are private. `--redact` omits cwd, environment values, package paths, config and adapter metadata, withholds runtime implementation details, and replaces module names with tokens. Compare private originals before redacting the comparison: independently assigned tokens are not stable IDs.
- **Probe** calls public searchers in order and stops at the first loader. It does not call that loader. Even a stock C searcher can load a shared library and run constructors; custom searchers can do anything. The public searchers and loaded table can differ from the registry or a custom `require`.
- **Load trace** calls the runtime's actual global `require` once. It wraps reachable searcher functions and their returned loaders, records event order, nesting and return types, and attempts to restore the wrappers. A cache hit may run no searcher at all. The CLI uses a [guarded trace](luarocks.md#trace-a-module-load) for an already-loaded LuaRocks loader and refuses it when identity cannot be verified. Code can replace wrappers or use saved function references; a trace is not a record of every call in the process. CPU timings are not wall time and include instrumentation overhead.

## Supervision

These commands require Python 3.9+. The default deadline is 5 seconds (`--timeout 1..30`). Program stdout and stderr are discarded; more than 64 KiB on either stream fails the operation. The report limit is 8 MiB. Probes visit at most 256 slots; load traces record at most 1,024 events across 32 instrumented levels.

- **Linux:** before starting the interpreter, the supervisor sets a hard [virtual address-space limit](https://man7.org/linux/man-pages/man2/getrlimit.2.html). It defaults to 512 MiB; use `--memory-mib 64..2048` to change it. A stricter inherited limit wins. Each descendant inherits its own limit; memory across the whole group is not capped.
- **Windows 10+:** the portable launcher creates a suspended child [in a job](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects) and verifies membership before letting it run. The same memory setting caps committed memory for each process and the job total. Closing the supervisor’s job handle terminates the remaining members, including after abrupt supervisor termination. If job creation or enrollment is unavailable, the command fails without running application code.
- **Other POSIX systems:** the deadline, output caps and process-group cleanup still apply. An explicit `--memory-mib` fails rather than silently running without the requested limit.

The POSIX supervisor terminates its process group on completion, timeout or handled cancellation. Processes that leave the group and uncatchable supervisor termination are outside that guarantee. A job or process group is not a sandbox. The application retains your permissions; filesystem, network and CPU use are not isolated. An application can catch allocation failures, and a failed observation alone does not prove it ran out of memory.

For [probe, trace and doctor JSON](schemas/require-lens-observation-v1.schema.json), use `--format json`. Probe and trace omit application output and error messages. With `--redact`, module names are withheld too. Status 0 means a result, 1 a miss or observed error, 2 a tool/usage error, and 3 incomplete evidence. A returned module can still produce an incomplete trace.

## Inspect multiple modules

    require-lens --lua /usr/bin/lua --modules app.router app.store --format json

Batch inspection runs the same static backend as its launcher in a fresh process per name, in input order. It cannot observe one module loading another. It accepts 1–16 names and static source/graph options, not startup files or standalone native-dependency reports. The default limit is 10 seconds per name and 16 MiB of total report data. An inspection error fails the batch without emitting a partial report; otherwise the exit status is the largest individual status. On Linux, a static inspection tool already running under its own GNU timeout may finish under that timer after a shell batch is cancelled. Each entry in the [batch report](schemas/require-lens-batch-v1.schema.json) contains its exit status and the original versioned static report.
