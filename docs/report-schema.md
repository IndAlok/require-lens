# Require Lens report schema v1

Every diagnosis produces one in-memory report. The text renderer and the JSON
renderer consume that same report. JSON output is one object followed by a
newline. It has no timestamps, process identifiers, host names or build-host
paths, so two identical runs are byte-identical.

## Top-level fields

| Field | Type | Meaning |
| --- | --- | --- |
| `schema_version` | integer | Always `1` for this schema. |
| `module` | string | The validated module name, unchanged. |
| `runtime` | object | The requested interpreter and the process model. |
| `outcome` | string | `located`, `blocked` or `uncertain`. |
| `selected` | object or `null` | The established selection, or `null`. |
| `candidates` | array | Ordered search candidates. |
| `findings` | array | Ordered findings. |
| `limits` | array | Human-readable inspection limits and assumptions. |

The keys appear in the order shown above. `runtime` keys appear in the order
`executable`, optional `executable_hex`, `version`, `model`, `init_suppressed`.
`version` is the interpreter's `_VERSION` value. `model` is `fresh-stock`.
`init_suppressed` lists the `LUA_INIT*` variables the launcher removed; it is a
documented v1 extension.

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
- `provisional`: the first readable match, but an earlier candidate could not
  be inspected, so `selected` is `null`.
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
| `LUA_FILE` | A Lua file was located. Its execution was not checked. |
| `C_FILE` | A native file has a usable entry point in its own `.dynsym`. |
| `SHADOWED` | One or more later readable candidates are shadowed. |
| `NO_MATCH` | The modeled search was exhausted with no readable candidate. |
| `DIRECTORY_MATCH` | A readable directory was selected and would fail to load. |
| `ELF_MISMATCH` | The native file is not an ELF object, is malformed, or has a proven class/endian/machine/type mismatch. |
| `ENTRY_UNCONFIRMED` | The expected `luaopen_` entry point is absent, undefined or unusual in this file. |
| `ABI_IMPORT_HINT` | A strong undefined import suggests a C API header mismatch. |
| `INSPECTION_LIMIT` | A relevant inspection limit prevents a definite answer. |

`DIRECTORY_MATCH` and the optional `*_hex` fields are documented v1
extensions. New finding codes and fields may be added in later versions; a
breaking change increments `schema_version`.

## Path bytes and redaction

Linux paths are byte strings, not necessarily UTF-8. JSON is always valid
UTF-8. For a path or executable containing invalid UTF-8, the normal field
replaces each invalid byte with U+FFFD and a sibling `path_hex` or
`executable_hex` field contains lowercase hex of the exact original bytes.
Decode the hex field to recover the path exactly.

Before sharing a report, redact `runtime.executable`, `selected.path`, each
candidate `path`, and paths embedded in `evidence` and `limits`. The
[redaction guide](redaction.md) shows what to remove and how to keep the
report useful.

## Outcomes and exit statuses

| Outcome | Exit | Meaning |
| --- | ---: | --- |
| `located` | 0 | Built-in/preload/source located, or native file passes the supported static checks. |
| `blocked` | 1 | Exhaustive modeled search missed, or the selected native file has a proven format mismatch. |
| `uncertain` | 3 | Likely ABI mismatch, unconfirmed entry point, unknown inspection or relevant limit. |
| none | 2 | Invalid CLI/runtime, or the tool itself cannot start or fulfill a required operation. |

For outcomes, stdout contains exactly one report. Exit 2 writes an error to
stderr and leaves stdout empty. `--help` and `--version` exit 0. A `located`
result is a preflight result: it does not show that the module ran.

## Minimal example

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
