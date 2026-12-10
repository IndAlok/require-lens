# Native dependency candidates

On Linux, static inspection records the selected ELF module's direct `DT_NEEDED`,
`DT_SONAME`, `DT_RPATH`, `DT_RUNPATH` and `NODEFLIB` metadata. It also checks a
bounded number of direct dependency paths derived from the selected object's
active embedded search path. `$ORIGIN` is expanded only when the selected module
path is absolute. Candidate files are classified without loading them.

The candidate list is evidence about paths named by the ELF object. A readable
file is not proof that the dynamic linker will select or load it. A missing
candidate under the embedded paths does not establish a missing dependency.
Require Lens does not currently resolve transitive native dependencies.

The scan does not inspect `LD_LIBRARY_PATH`, the loader cache, default or
hardware-capability directories, secure-execution state, or libc-specific
behavior. Relative paths and dynamic tokens other than `$ORIGIN` are left
unresolved. An empty complete path tag is not turned into a current-directory
candidate; empty components inside a non-empty colon-separated list are
reported as working-directory dependent. This matches glibc's `dl-load.c`
handling of empty RPATH/RUNPATH values, but is not asserted for every Linux
loader. Symlink targets are not canonicalized for `$ORIGIN` expansion.
Repeated active RPATH/RUNPATH tags are left unresolved because the selected
entry is not established. Inspection limits appear in the report.

For glibc, `ld.so` searches an object's `DT_RPATH` only when it has no
`DT_RUNPATH`, then considers `LD_LIBRARY_PATH`, then `DT_RUNPATH`, the loader
cache, and default paths. `DT_RUNPATH` applies to direct dependencies, while
`DT_RPATH` can affect descendants. Secure-execution mode can ignore
`LD_LIBRARY_PATH`. These rules do not describe every Linux dynamic loader; see
the [Linux `ld.so(8)` manual](https://manpages.debian.org/testing/manpages/ld.so.8.en.html)
and glibc's [`elf/dl-load.c`](https://github.com/bminor/glibc/blob/master/elf/dl-load.c#L3124-L3184).

An outcome of `located` means the Lua search model selected a module path. It
does not mean the module's native dependencies will load successfully. The
static dependency note helps identify relevant embedded candidates; an actual
load result requires an explicitly authorized `require()` in a controlled
process or cooperative application observation.

## Reproduce a missing provider

Run `make demo-native-dependencies` on Linux with a C compiler and a standalone
Lua interpreter plus its matching headers. The fixture loads successfully,
then the script hides its private dependency, captures the actual `require()`
failure, and runs static inspection again. The script restores the fixture and
checks the corrected load before cleaning its temporary directory.

The captured run reports the `liblensdep.so` `$ORIGIN` candidate as a readable
regular file before it is hidden and as absent afterward. Lua's actual loader
then reports `liblensdep.so: cannot open shared object file`. The Require Lens
outcome remains `located` because the module path was selected; the evidence
does not promote an uninspected system or environment search to a proven
failure. The integration regression also runs this sequence across the pinned
runtime matrix (`python3 tests/cli/run_acceptance.py --cases r12`).
For this fixture, restoring `liblensdep.so` under `$ORIGIN/deps` fixes the load;
for an application, correct the dependency installation or the module's
intended runtime search path, then verify with that application.

The captured missing-provider output is:

```text
Embedded provider candidates (DT_RUNPATH, static only): "liblensdep.so" => <path-dir-1>/deps/liblensdep.so: not present at inspection time
<interpreter>: error loading module 'demo' from file '<project>/demo.so':
    liblensdep.so: cannot open shared object file: No such file or directory
```
