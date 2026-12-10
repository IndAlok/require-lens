# Security model

Static inspection, supervised CLI execution and in-process tracing have different trust boundaries.

## Static CLI

The default CLI models a fresh trusted Lua interpreter. It suppresses Lua
startup hooks and runs Require Lens' own diagnostic code. It does not execute
the target module, preload loader, custom searcher, native candidate, project
script or package metadata. It reads paths, filesystem metadata and bounded
native headers or tool output. A result is static evidence, not proof that an
application will load the module.

The portable source check may briefly copy up to 1 MiB of selected source into
a private temporary directory so the target interpreter reads the exact bytes
in binary mode. It removes that directory after the bounded compile check; it
does not write a cache or modify the selected file.

The interpreter path and system inspection tools are trusted inputs. Do not
point the CLI at a malicious interpreter. Filesystem state can change while an
inspection is in progress, and static native parsing cannot establish every
dynamic-loader decision.

`--compare-snapshots` invokes the selected interpreter to run the trusted
Require Lens comparison helper. It accepts only bounded regular files and
does not execute snapshot contents, target modules, searchers or preload
loaders. Lua startup hooks are removed for that operation. The interpreter,
its linked runtime and platform dynamic-loader environment remain trusted. The
Linux shell launcher starts its Python helper with `-I -S`; direct invocation
of `require-lens.py` trusts that Python interpreter's startup environment. The
operation bounds each input to 8 MiB, runtime to 10 seconds, stdout to 8 MiB
and stderr to 64 KiB. Timeouts and output overflow terminate the child process
group on POSIX systems; Windows terminates the child process.

## Supervised execution

`--startup FILE` executes that file. `--probe-searchers` invokes searchers,
including ones that can open a native library. `--trace-load` calls the real
`require` and can execute the module and its dependencies. Use these modes
only with applications you trust. The child retains your permissions. On
Linux, an address-space limit applies separately to each process. On Windows
10+, the launcher verifies job membership before it resumes the child and
limits both per-process and total job memory. An unsupported Windows job
configuration fails closed. Neither facility isolates filesystem or network
access. See [observed modes](observed-modes.md) for deadlines, cancellation
and other limits.

Use `--snapshot --redact` for a shareable starting point, not a guarantee of
anonymity. It withholds context and package paths, adapter metadata and module
identities. Compare private originals before redacting the difference:
anonymized names do not carry stable identity across snapshots.

## Live API

`docs/library-api.md` describes the cooperative Lua API. Snapshotting reads
public tables without invoking searchers. Probing and tracing execute
application-provided callbacks in the current process and have no OS sandbox,
timeout, cancellation, or child-process cleanup. Use them only in an
application session you control.

## Reports

Reports can contain paths and, when explicitly requested, arbitrary
searcher-provided messages. `--redact` masks recognized paths and common
credential assignments before rendering, but pattern-based redaction cannot
guarantee removal of every secret in arbitrary text. Review a report before
sharing it. Require Lens does not send reports or other data over the network.

Report security issues [privately](../SECURITY.md), without putting secrets in
a public issue.
