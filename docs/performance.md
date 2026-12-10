# Performance measurements

Run the Linux benchmark suite against a trusted standalone Lua interpreter:

```sh
make bench LUA="$PWD/.deps/lua-5.4.8/bin/lua"
```

Use `python3 tools/benchmark.py --help` for repetition, timeout and JSON-output
options. The suite measures static resolution, `package.searchpath` where the
runtime provides it, long and repeated paths, five separate module checks,
snapshot comparison, source requires with and without cooperative tracing,
recursive graph reports, native symbol evidence, embedded ELF dependency
candidates, and a 16 MiB ELF fixture. When the local `v1.0.0` Git tag is
available, it also builds that source revision and measures the same basic
resolution case for comparison.

Each timing sample uses a fresh process after one warm-up. Results include
minimum, median, p95 and maximum wall time and output size. An extra untimed
pass records the direct command process's kernel-maintained peak RSS from Linux
`/proc`; this excludes descendants. The JSON output records the interpreter,
host, benchmark configuration and limitations. Pass `--output result.json` to
save the report.

These are end-to-end measurements, not isolated function microbenchmarks.
Wall time includes interpreter and launcher startup. RSS collection runs
separately and does not affect the measured time. The five-module case is five CLI invocations because the CLI has no
batch operation. The tracing case executes only generated local Lua modules.
Filesystem caches are warmed. Results vary by host and should not be presented
as universal performance claims. Building the `v1.0.0` comparison executes the
tagged project's local `make build` scripts in a temporary directory. This
suite does not measure child-process memory, macOS or Windows native
inspection, a complete transitive native dependency graph, or large
adversarial parser inputs.

## Captured Linux run

The checked-in [JSON report](performance-baseline-lua-5.4.8-linux-x86_64.json)
was captured on 2026-12-10 from commit `71fa954` on Linux x86-64 with PUC Lua
5.4.8. It used seven timed samples per case, one warm-up, and a separate RSS
pass. The table shows observed medians and nearest-rank p95 values:

| Case | Median ms | p95 ms | Peak RSS KiB |
| --- | ---: | ---: | ---: |
| Basic static resolution | 64.341 | 64.988 | 3,172 |
| `package.searchpath` | 1.712 | 3.892 | 376 |
| 48-template search path | 314.531 | 419.471 | 3,324 |
| 32 repeated missing candidates | 215.441 | 318.109 | 3,040 |
| Five separate module checks | 578.126 | 928.380 | 3,216 |
| Snapshot comparison | 114.399 | 167.154 | 15,108 |
| 24 source requires, plain | 3.920 | 4.186 | 376 |
| 24 source requires, traced | 8.649 | 16.182 | 424 |
| Recursive dependency report | 417.442 | 466.251 | 3,336 |
| Native symbol inspection | 64.463 | 115.181 | 3,172 |
| Embedded dependency candidates | 64.163 | 115.200 | 3,260 |
| 16 MiB native file | 64.249 | 114.309 | 3,216 |
| v1.0.0 basic resolution | 32.636 | 65.605 | 2,592 |

On this run, basic CLI diagnosis took about twice as long as the tagged
v1.0.0 CLI and much longer than `package.searchpath`; Require Lens also
produced a larger report and additional source and native evidence. The result
does not show a speedup. Long-path and graph cases are the most expensive
measured operations, and this baseline provides data for later profiling and
targeted optimization.
