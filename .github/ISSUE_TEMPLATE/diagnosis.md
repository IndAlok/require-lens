---
name: Module diagnosis
about: A require/loading failure diagnosed with Require Lens
title: "[diagnosis] "
labels: ["needs-triage"]
---

## What happened

Describe the module, the interpreter version and what you expected.

## Redacted report

Paste the JSON from `require-lens --lua /path/to/lua --format json MODULE`.
Follow `docs/redaction.md` first. Keep symbol names and the selected path's
file name, but remove home directories, private project names and
credentials.

```json
{}
```

## Environment

- OS/architecture:
- Require Lens version:
- Interpreter source (distribution, built from source, rock tree):
- Install command or build steps:

## Real error

Paste the error from actually running `require` with the same interpreter and
environment, if available. This is separate evidence from the static report.
