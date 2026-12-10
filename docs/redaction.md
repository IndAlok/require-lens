# Redacting reports

Use `--redact` to create a shareable text or JSON report:

```sh
require-lens --lua /path/to/lua --format json --redact lpeg
```

The report is copied and redacted before rendering; the diagnostic itself is
unchanged. JSON includes `"redacted": true`. Path fields receive deterministic
placeholders such as `<interpreter>`, `<project-path-1>`, `<project-dir-1>` and
`<path-1>`. Repeated paths share a placeholder. Invalid path bytes are removed
with the path, and redacted path fields never emit `path_hex` or
`executable_hex`.

For schema v2–v4 reports, the root module name and literal dependency names are
replaced with stable `__rl_redacted_module_N` identifiers. Repeated names keep
the same identifier, so dependency relationships remain visible without
exposing those names. Findings and limits mask matching identifier tokens
and native entry-point spellings. Schema v1 retains the top-level module
name; use a v2–v4 report if that name is sensitive.

The redactor also replaces recognized Unix, drive-letter and UNC paths found
in report text, and masks values assigned to common secret labels such as `token`,
`password`, `secret`, `api_key`, `private_key` and `authorization`. It handles
Bearer credentials and quoted assignments. Placeholder numbering is stable for
identical reports.

For cooperative snapshot schema v2, call `rl.redact_snapshot(snapshot, {
path_prefixes = { "/home/alice", "/work/private-project" } })` before encoding
or sharing it. It returns a copy, replaces matching path prefixes throughout
string values and object keys, and assigns stable placeholders to names in the
snapshot's loaded and preload lists. Prefix matching is literal and
case-sensitive; provide every spelling or case variant that may occur. Prefixes
must be absolute Unix, drive-letter, or UNC paths. Replacements preserve the
remaining path suffix so distinct paths remain distinguishable. V1 snapshots
remain readable and comparable, but this redaction API accepts v2 only.

Redaction is bounded to 10,000 report nodes, 2,048 recognized paths and
65,536 bytes per text value. If a report exceeds these limits, the command
returns an error without rendering that report.

## Limits

Static reports do not include a complete environment dump, source contents or
credentials. The redactor does not inspect every environment variable. Its
path and secret recognition is pattern based, so it cannot guarantee removal
of every secret embedded in arbitrary interpreter errors, user-generated
messages, encoded data or unfamiliar credential formats. Review a report before
sharing it, especially when it contains custom searcher output or trace events.

Redaction only changes the returned report or snapshot copy. It does not alter
files, caches, environment variables or the process being diagnosed. Require
Lens does not upload reports or send telemetry.
