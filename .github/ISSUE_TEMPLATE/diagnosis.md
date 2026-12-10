---
name: Module diagnosis
about: A module lookup or loading failure
title: "[diagnosis] "
labels: question
---

## environment

Which module failed? Give the Require Lens version, interpreter build, OS,
architecture and how the module was installed. Use a public fixture name if
the real name is private.

## static result

Which search stage, candidate or finding needs an explanation? If useful,
quote the relevant lines from:

```sh
require-lens --lua /path/to/lua --redact MODULE
```

Review the excerpt before posting. Redaction does not remove every module
name or secret. Do not attach full logs, environment dumps or private files.

## observed result

If you already tried the module with the same interpreter, what happened?
Quote the relevant error or describe the difference. A static report is
enough to ask a question; do not run untrusted code to complete this section.
