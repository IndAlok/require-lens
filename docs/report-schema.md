# Report formats

Choose a schema by command and version, not by the version number alone:

- Default static diagnosis: [v1](schemas/require-lens-report-v1.schema.json).
  Source dependency reports use the static schemas described below.
- `--native-dependencies`: [native dependency report](schemas/require-lens-native-dependencies-v2.schema.json).
- `--snapshot`: [context snapshot v2](schemas/require-lens-snapshot-v2.schema.json).
  `--compare-snapshots`: [comparison v1](schemas/require-lens-snapshot-comparison-v1.schema.json).
- `--doctor`, `--probe-searchers`, `--trace-load`: [observation v1](schemas/require-lens-observation-v1.schema.json).
- `--modules`: [batch v1](schemas/require-lens-batch-v1.schema.json); each entry carries a static report.

## Static diagnosis v1

Each static diagnosis produces one in-memory report. The text renderer and the JSON
renderer consume that same report. JSON output is one object followed by a
newline. It has no timestamps, process identifiers, host names or build-host
paths, so two identical runs are byte-identical.

## Top-level fields

| Field | Type | Meaning |
| --- | --- | --- |
| `schema_version` | integer | Always `1` for this schema. |
| `redacted` | boolean, optional | Present as `true` when the report was rendered with `--redact`. |
| `module` | string | The validated module name, unchanged. |
| `runtime` | object | The requested interpreter and the process model. |
| `outcome` | string | `located`, `blocked` or `uncertain`. |
| `selected` | object or `null` | The established selection, or `null`. |
| `candidates` | array | Ordered search candidates. |
| `findings` | array | Ordered findings. |
| `limits` | array | Human-readable inspection limits and assumptions. |

The keys appear in the order shown above. `runtime` keys appear in the order
`executable`, optional `executable_hex`, `version`, `runtime_name`, `family`,
`implementation`, `integer_representation`, `searchers_field`, `model`,
`init_suppressed`.
`version` is the interpreter's `_VERSION` value. `model` is `fresh-stock`.
`init_suppressed` lists the `LUA_INIT*` variables the launcher removed; it is a
documented v1 extension.

The machine-readable v1 schema is
[`schemas/require-lens-report-v1.schema.json`](schemas/require-lens-report-v1.schema.json).
It describes the static CLI report only. The cooperative in-process diagnostics
API has a separate Lua return value and is not represented by this schema.
Schema v1 is closed: adding or removing a field, changing a field's meaning, or
adding an enum value requires a new `schema_version` and schema document. This
lets consumers reject unknown report shapes rather than silently misread them.

## Snapshot comparison schema

The CLI's `--compare-snapshots LEFT RIGHT` operation emits a separate
[`snapshot comparison v1 schema`](schemas/require-lens-snapshot-comparison-v1.schema.json).
It accepts matching cooperative snapshot schema v1 or v2 inputs and reports
changed JSON Pointer paths and value types without including changed string
values. V2 comparison includes caller-supplied CWD and Lua path variables.
Loaded and preload module names remain visible unless `--redact` is used;
redaction also replaces the observed runtime identity strings. Outcomes are
`identical`, `different`, or `incomplete`; the command uses exit codes 0, 1, and
3 respectively, while invalid input or tool errors exit 2. This schema does not
change the existing static module report schemas.

## Schema v2: optional source evidence

Schema v1 remains the default. Passing `--source-dependencies` selects schema
v2, validated by
[`schemas/require-lens-report-v2.schema.json`](schemas/require-lens-report-v2.schema.json).
V2 keeps the v1 resolution fields and adds a required `source_analysis` object.
Its lexical evidence is always marked incomplete, is limited to the selected
compiler-accepted source, and does not resolve the listed module names.

`source_analysis.status` is `partial` when the scan ran, `unavailable` when a
selected source could not be scanned, or `not_applicable` when the operation
did not select a source file. `literal_requires` contains module names and line
numbers. `dynamic_calls`, `unsupported_literals`, and `truncated` describe
observed gaps. The schema does not describe a dependency graph or assert that
the listed expressions execute.

Consumers that accept both versions should dispatch on `schema_version` and
validate each report against its matching schema. V1 output and its enum set
remain unchanged for callers that do not request source dependency evidence.

## Schema v3: direct dependency resolution

`--dependency-graph` enables the same source scan and resolves its direct
literal module names using the fresh-stock resolver. It emits schema v3,
validated by
[`schemas/require-lens-report-v3.schema.json`](schemas/require-lens-report-v3.schema.json).
The graph has a fixed depth of one: the requested module and its directly
listed dependencies. It does not read or parse dependency source files, recurse
into transitive dependencies, call searchers, or load modules. A `candidate`
means a filesystem selection was statically established; it does not mean
`require()` succeeded. `loaded` and `preloaded` describe the fresh-process
tables observed by the diagnostic, not an initialized application.

Repeated literal calls share a node, and a direct self-reference is marked as
a cycle. Missing, provisional and otherwise uncertain resolutions are retained
as graph nodes. The node and edge budgets are fixed in this schema. If evidence
is truncated, the graph says so; `complete` is always `false` because lexical
scanning and static resolution cannot establish the full runtime dependency
graph. V1 and v2 remain unchanged when the graph option is not requested.

## Schema v4: bounded recursive dependency resolution

Passing `--dependency-graph-depth 1`, `2`, or `3` opts into schema v4,
validated by
[`schemas/require-lens-report-v4.schema.json`](schemas/require-lens-report-v4.schema.json).
It preserves the v1 resolution fields and v2 source evidence while adding a
depth-limited graph. Selected child Lua source files are compiled without
invoking their chunks, then scanned for direct literal `require` calls. Custom
searchers, computed names, and runtime-only behavior remain outside the model.

The graph records each node's `scan_status` and the number of child files
scanned. It caps traversal at 32 nodes, 64 edges, eight child-source scans, and
depth three. `truncated` is true when a resource budget or source scanner limit
prevents collecting all evidence; reaching the requested depth is reported as
`depth-limit` on eligible leaf nodes. The graph always sets `complete` to
`false`. A candidate is a static selection, not proof of a successful load.
The existing `--dependency-graph` command and schema v3 remain unchanged.

## Selection

`selected` is JSON `null` when no selection is established. A built-in
selection has only `stage`, whose value is `loaded` or `preload` and which
never has a filesystem path. A filesystem selection has `stage` (`lua`, `c`
or `croot`) and `path`. A `selected` path is the exact byte spelling produced
by the interpreter's search, including relative paths.

## Candidates

Each candidate has `stage`, `path` and `state`, in actual search order.
`stage` is `lua`, `c` or `croot`. `state` is one of:

- `missing`: no readable file exists at that path, or the path cannot be
  opened by Linux (an over-budget path length).
- `unreadable`: permission or another inspection failure prevents a decision.
- `selected`: the established first readable match.
- `shadowed`: a later readable match that `require` will not use.
- `possible`: a candidate may be selected because an earlier search result is
  uncertain.
- `provisional`: the first readable match, but an earlier candidate could not
  be inspected, so `selected` is `null`.
- `entrypoint_unconfirmed`: the first readable root library exists, but static
  inspection did not establish its all-in-one entry point.
- `possible_selection`: an earlier root-library candidate may change which
  readable root library supplies the requested entry point.
- `uninspected`: a special file, race, tool failure or other limit prevented
  classification.

## Findings

Each finding has `code`, `confidence`, `evidence` and `action`. `confidence`
is `observed` for a directly established fact or `likely` for a hypothesis.
`evidence` says what was seen; `action` says what to do next. Findings are
sorted by the canonical code order below, then by evidence bytes:

| Code | Meaning |
| --- | --- |
| `ALREADY_LOADED` | A truthy `package.loaded` entry wins. |
| `PRELOADED` | A function in `package.preload` wins. |
| `LUA_FILE` | A Lua file was selected. Source evidence may include a target-compiler syntax result without invoking the chunk; bytecode evidence is limited to a bounded header check. |
| `C_FILE` | A native file has a usable entry point in its own `.dynsym`. |
| `SHADOWED` | One or more later readable candidates are shadowed. |
| `NO_MATCH` | The modeled search was exhausted with no readable candidate. |
| `DIRECTORY_MATCH` | A readable directory was selected and would fail to load. |
| `ELF_MISMATCH` | The native file is not an ELF object, is malformed, or has a proven class/endian/machine/type mismatch. |
| `ENTRY_UNCONFIRMED` | The expected `luaopen_` entry point is absent, undefined or unusual in this file. |
| `ABI_IMPORT_HINT` | A strong undefined import suggests a C API header mismatch. |
| `INSPECTION_LIMIT` | A relevant inspection limit prevents a definite answer. |

`DIRECTORY_MATCH` and the optional `*_hex` fields are part of v1. Any report
shape or enum change requires a new version.

## Path bytes and redaction

Linux paths are byte strings, not necessarily UTF-8. JSON is always valid
UTF-8. For a path or executable containing invalid UTF-8, the normal field
replaces each invalid byte with U+FFFD and a sibling `path_hex` or
`executable_hex` field contains lowercase hex of the exact original bytes.
Decode the hex field to recover the path exactly.

Use `--redact` to replace report paths and recognized secret values before
rendering. Redacted path fields omit the reversible `*_hex` extension. The
[redaction guide](redaction.md) documents placeholders and its limits; review
reports containing arbitrary error or user-generated text before sharing.

## Outcomes and exit statuses

| Outcome | Exit | Meaning |
| --- | ---: | --- |
| `located` | 0 | Built-in/preload/source located, or native file passes the supported static checks. |
| `blocked` | 1 | Exhaustive modeled search missed, or static evidence proves the selected Lua/native file will be rejected before its module body runs. |
| `uncertain` | 3 | Likely ABI mismatch, unconfirmed entry point, unknown inspection or relevant limit. |
| none | 2 | Invalid CLI/runtime, or the tool itself cannot start or fulfill a required operation. |

For outcomes, stdout contains exactly one report. Exit 2 writes an error to
stderr and leaves stdout empty. `--help` and `--version` exit 0. A `located`
result is a preflight result: it does not show that the module ran.

## Example excerpt

This excerpt shows the selection and findings fields; it omits runtime fields
for brevity and is not a complete schema-valid report.

```json
{
  "schema_version": 1,
  "module": "lpeg",
  "runtime": {
    "executable": "/opt/lua54/bin/lua",
    "version": "Lua 5.4",
    "model": "fresh-stock",
    "init_suppressed": []
  },
  "outcome": "uncertain",
  "selected": { "stage": "c", "path": "./modules/5.3.6/lpeg.so" },
  "candidates": [
    { "stage": "lua", "path": "./empty/lpeg.lua", "state": "missing" },
    { "stage": "c", "path": "./modules/5.3.6/lpeg.so", "state": "selected" }
  ],
  "findings": [
    {
      "code": "C_FILE",
      "confidence": "observed",
      "evidence": "The selected file exports luaopen_lpeg.",
      "action": "Use this path to identify the active install tree."
    },
    {
      "code": "ABI_IMPORT_HINT",
      "confidence": "likely",
      "evidence": "The selected file imports lua_newuserdata under stock Lua 5.4.",
      "action": "Rebuild LPeg against the headers for this interpreter."
    }
  ],
  "limits": []
}
```

Portable header inspection may emit `NATIVE_MISMATCH` for an observed format,
architecture or shared-library type mismatch. Viable or unrecognized headers
with unverified exports use the existing `INSPECTION_LIMIT` code and exit 3.

The [native dependency report](native-dependencies.md) is a separate
[versioned schema](schemas/require-lens-native-dependencies-v2.schema.json),
not a new version of the static report.
