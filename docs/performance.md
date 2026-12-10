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
