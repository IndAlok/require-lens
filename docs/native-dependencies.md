# Native dependencies

A Lua file search and a native-library load answer different questions. A
default report can locate a module, identify an incompatible object, or find a
Lua entry point. It does not establish that the platform loader can open the
module, resolve its imports, or call the entry point successfully.

To inspect a native candidate without loading it:

```sh
require-lens --lua /absolute/path/to/lua --native-dependencies demo
require-lens --lua /absolute/path/to/lua --native-dependencies --format json --redact demo
```

This is a separate report, not an extra field in the ordinary static report.
Exit 0 means the root's dependency declarations were inspected; 3 means they
were unavailable or the module did not select a native candidate. Neither
means the library loaded. For an all-in-one C searcher, the root library is
provisional until the requested submodule entry point is established.

## Linux ELF

The graph follows `DT_NEEDED` declarations breadth first. An edge records the
requesting object, library name, candidate path, its source and inspection
state. Several edges can represent alternative paths for one dependency.

- An absolute dependency pathname is checked directly. For a bare name, the
  model considers object and ancestor `DT_RPATH` where applicable, absolute
  `LD_LIBRARY_PATH` components, the object's `DT_RUNPATH`, and up to four
  matching paths in the host glibc cache (`/sbin/ldconfig -p`, read-only).
  RUNPATH is not inherited. An object with RUNPATH does not use ancestor RPATH.
  Cache candidates are omitted for `NODEFLIB` rather than guessing which
  entries the loader regards as default directories.
- `$ORIGIN` and `${ORIGIN}` refer to the declaring object's directory. A
  relative module filename is anchored to the process working directory.
  Empty or relative search-directory components, ambiguous repeated tags and
  other dynamic tokens are not expanded. Symlinks are not canonicalized.
- A readable candidate is checked for ELF class, byte order, machine and
  `ET_DYN` before its declarations are followed. Stable file identity is
  checked across metadata reads. A repeated identity records a cycle or
  shared candidate, without assuming alternative ancestor paths are equivalent.
- Symbols show the root entry-point spellings and a bounded set of its strong
  imports; matching public definitions in candidate objects and the requested
  interpreter are listed separately. Compare `symbol@VER` imports with
  `symbol@@VER` (default) and `symbol@VER` (non-default) definitions. Matching
  names or version labels do not prove which definition is bound or whether
  the ABI matches.

This is a conditional glibc path model, not detection of the process's libc
or a simulation of `dlopen`. It does not reconstruct the main executable's
inherited search paths, default directories, hwcaps selection, loader
namespaces, secure-execution policy, preloads, audit hooks, or musl semantics.
A missing candidate means **that path** was missing. A cache entry or symbol
definition is likewise not an observed provider.

Limits per graph: 10 objects (including any interpreter symbol table), 48
edges, 32 candidate probes, three dependency levels, 16 search directories,
32 additional root imports, 128 symbol observations, and 64 MiB per file.
Limits and unavailable tools are reported. The shell backend bounds GNU
`readelf` output to 2 MiB per call; portable Linux uses `/usr/bin/readelf` and
a 64 KiB capture. The default static report remains shallow.

## macOS and Windows

On macOS, the portable launcher follows absolute install names,
`@loader_path`, `@executable_path` and `@rpath` candidates. Each image's
`LC_RPATH` is interpreted relative to the image that declared it; ancestor
rpaths are retained along that candidate chain. Weak loads, reexports, upward
and lazy loads remain distinct. An rpath declaration names a search
directory, not a library. `LC_ID_DYLIB`, build platform, minimum OS and SDK
are recorded when present. The version numbers are declarations, not a test
of whether the current OS will load the image.

The dyld shared cache may contain an image with no corresponding on-disk
file. Executable rpaths, environment overrides, signatures, entitlements,
subtype selection and the actual load chain are not reconstructed. If the
interpreter itself is universal and its active CPU is unknown, no slice is
guessed.

On Windows, the graph distinguishes immediate and RVA-based delay imports.
For bare DLL names it checks the requested executable's directory, **not**
the importing DLL's directory. API-set names are labeled as contract names;
they need not correspond to physical files. For named Lua exports whose RVA
points inside the export directory, the graph reports the DLL-and-symbol
forwarder string (including ordinal spellings) without resolving it. No
API-set host, KnownDLL mapping, activation context, package graph, registered DLL
directory or process search policy is inferred. An absent application-local
DLL is not a missing dependency verdict.

Both models use the ELF graph's node, edge, depth and probe budgets.
Ordinary static inspection can additionally use macOS `nm` or system-installed
Windows LLVM for Lua symbol evidence.

## Share and verify

The [native v2 schema](schemas/require-lens-native-dependencies-v2.schema.json)
adds Mach-O build metadata and cross-platform edge types. The
[v1 schema](schemas/require-lens-native-dependencies-v1.schema.json) remains
available for older reports. With `--redact`, paths, install names, dependency names,
symbols and version labels are replaced by report-local identifiers. Relations
and node counts remain visible. Invalid UTF-8 in unredacted strings is
displayed with replacement characters.

`make demo-native-dependencies` compares static evidence with a real load of
a generated module before and after its private dependency is hidden. R27
compares a three-library fixture against the pinned interpreters, including
inherited RPATH versus direct-only RUNPATH, versioned symbols, aliases and a
cycle. These controlled loads are test oracles, not part of inspection.

The portable matrix compiles and statically checks a three-library fixture on
each host, then hides its leaf and checks the changed graph. In a source checkout, `tests/native/test_binary_corpus.py --wheel-dir DIR --lua LUA`
checks five hash-pinned Lupa wheels: ELF and PE on x86-64 and ARM64 and both
slices of a universal Mach-O image. Use `--fetch` instead of `--wheel-dir` to
download the same files without installing them. Neither test loads an
inspected native fixture.

References: [ELF dynamic linking](https://gabi.xinuos.com/elf/08-dynamic.html),
[glibc 2.40 path search](https://github.com/bminor/glibc/blob/glibc-2.40/elf/dl-load.c),
[GNU symbol versioning](https://sourceware.org/binutils/docs/ld/VERSION.html),
[Apple Mach-O load commands](https://github.com/apple-oss-distributions/xnu/blob/main/EXTERNAL_HEADERS/mach-o/loader.h),
[Apple dyld path variables](https://github.com/apple-oss-distributions/dyld/blob/main/doc/man/man1/dyld.1),
[Windows DLL search order](https://learn.microsoft.com/en-us/windows/win32/dlls/dynamic-link-library-search-order),
[Windows API sets](https://learn.microsoft.com/en-us/windows/win32/apiindex/windows-apisets),
[Microsoft PE specification](https://learn.microsoft.com/en-us/windows/win32/debug/pe-format),
and [Lua's platform symbol lookup](https://www.lua.org/source/5.4/loadlib.c.html).
