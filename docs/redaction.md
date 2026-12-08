# Redacting a report before sharing it

A report can contain paths from your home directory, staged install trees,
rock trees and build directories. Remove or replace those strings before
posting it publicly.

## Fields to review

- `runtime.executable`, and `executable_hex` when present.
- `selected.path`, and `path_hex` when present.
- Every `candidates[].path`, and `path_hex` when present.
- Paths embedded in `findings[].evidence`, `findings[].action` and `limits`.
- Environment-derived `LUA_PATH` / `LUA_CPATH` values that appear as
  candidate paths.

Keep `schema_version`, `module`, `runtime.version`, `runtime.model`,
`outcome`, `stage`, `state`, finding `code`, `confidence`, and the symbol names
in evidence. They are usually enough for a maintainer to understand the
problem. If you must redact bytes in a `path_hex` field, replace the whole
field with a note instead of trying to edit individual hex pairs.

## Safe sharing checklist

1. Replace home directory prefixes with `~`.
2. Replace private project or employer names with `project-a`.
3. Keep the selected path, the entry point and the import names visible.
4. Do not include the source tree, credentials or private checkout URLs.
5. State whether the report came from the source launcher, an installed
   launcher, or a wrapper.

The issue template in `.github/ISSUE_TEMPLATE/diagnosis.md` requests this
redacted report.
