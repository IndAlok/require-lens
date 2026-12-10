# Performance

Build the checkout and run the Linux suite with a trusted interpreter:

```sh
make build
python3 tools/benchmark.py --lua "$PWD/.deps/lua-5.4.8/bin/lua" --output result.json
```

## 2.0.0 on Linux x86-64

The [2.0.0 measurements](performance-v2.0.0-linux-x86_64.json) cover 15 cases
with PUC Lua 5.4.8, seven timed samples per case and one warm-up. Selected medians:

| Operation | Median ms |
| --- | ---: |
| Find one installed source module | 62.850 |
| v1.0.0 CLI, same module | 24.497 |
| `package.searchpath`, same module | 1.403 |
| Search 48 templates | 263.505 |
| Search 32 repeated misses | 114.004 |
| Check five modules, separate CLI invocations | 228.001 |
| Check five modules, one batch | 351.891 |
| Resolve a recursive source graph | 312.608 |
| Inspect a native dependency graph | 196.017 |

For a basic lookup, 2.0.0 remained slower than v1.0.0. It also checks the
selected source with the target compiler. `package.searchpath` only searches
the Lua path. A batch starts a fresh diagnosis for each name; it did not reduce
latency for this fixture.

A separate run compared 2.0.0 with development revision `d1e20bc` in 31
alternating pairs. Both selected the same source file. Median wall time fell
from 61.509 to 52.178 ms; the median difference within pairs was 9.830 ms.
GNU tool invocations fell from 28 to 21: 13 `timeout`, 6 `stat`, 2 `head` and no
`readelf`, versus 16, 7, 3 and 2. These counts come from separate instrumented
runs, not from the timed samples. The lookup skips the ELF tool probe, reads
source in the bounded compiler helper and checks both interpreter identities in
one `stat` call. File classification results are not cached.

To compare with another checked-out and built launcher:

```sh
python3 tools/benchmark.py --lua "$PWD/.deps/lua-5.4.8/bin/lua" \
  --compare-cli /path/to/older/checkout/bin/require-lens --repetitions 31 --output paired.json
```

## Reading the results

Each sample starts fresh processes on a warm filesystem. Wall time includes
process startup. The suite measures v1.0.0 only when its tag is available
locally and its CLI supports the interpreter.

An untimed pass samples Linux `/proc` roughly every 2 ms. Direct-process RSS
is the largest observed `VmHWM`. Tree RSS sums sampled resident sizes, so it
can count shared pages twice and miss short-lived children. Tool counts cover
the four named utilities, not every process. A single memory sample does not
establish a memory improvement.

Earlier [suite](performance-linux-x86_64.json) and
[paired](performance-paired-lua-5.4.8-linux-x86_64.json) results describe
development payloads, not 2.0.0. The [original baseline](performance-baseline-lua-5.4.8-linux-x86_64.json)
used a polling wait; do not compare its short timings numerically with the
exit-notification timer.

## Portable launcher

```sh
python3 tools/portable-ci.py 5.5.1 "$PWD/.deps/lua-5.5.1/bin/lua" \
  --performance-output portable-benchmark.json
```

This smoke-tests the extracted ZIP, then measures seven fresh portable
diagnoses and seven `package.searchpath` lookups. A [development run on Linux x86-64](performance-portable-linux-x86_64.json)
with Lua 5.5.1 recorded medians of 106.074 and 2.426 ms. It used the Python
launcher, not the Linux shell backend in the table above. The six configured
Lua 5.5.1 CI runners collect the same JSON. No 2.0.0 hosted timings are
reported here.
