# Contributing to Require Lens

If a report disagrees with Lua, start with the smallest public fixture that
shows the difference. Include the Require Lens version, interpreter, OS and
architecture. Distinguish what the static report predicted from what the
interpreter actually did. Only run `require` on code you trust.

For crashes or installation failures, use the [tool bug form](https://github.com/IndAlok/require-lens/issues/new?template=bug.md).
For module lookup questions, use the [diagnosis form](https://github.com/IndAlok/require-lens/issues/new?template=diagnosis.md).
Share the relevant lines, not full logs or environment dumps. Review the
[redaction guide](docs/redaction.md) before posting output. Report suspected
vulnerabilities [privately](SECURITY.md), not in an issue or pull request.

## Develop and test

From a Linux checkout:

```sh
make bootstrap
make test
```

Bootstrap downloads pinned sources and builds the local interpreters. The
fast suite runs against PUC Lua 5.1–5.5, a Lua 5.4 build with 32-bit integers,
and LuaJIT 2.1. Keep bundled Lua source compatible with Lua 5.1.

- **Resolution or native diagnosis:** add a case under `tests/cli/cases/` that
  compares the report with an independent observation. Run `make test-matrix`.
  A matching file or exported symbol is not proof that loading succeeds.
- **Cooperative diagnostics:** test passive observations separately from
  callbacks that execute application code. Add host-specific behavior in
  `examples/adapters/` and use the relevant [integration fixture](docs/testing.md).
- **Report formats:** preserve existing [schema versions](docs/report-schema.md).
  Validate actual CLI output, including redacted output, not just example JSON.
- **Installation or distribution:** update `tools/package-content.txt` when
  shipped documentation or examples change. Run `make verify-release` to
  check both archives and a clean install.

## Submit a change

Open a pull request against `main`. Explain the user-visible change and name
the tests, interpreter builds and platforms you checked. For a fix, include
the case that failed before the patch. Call out compatibility changes or
platforms you could not verify rather than implying they passed.
