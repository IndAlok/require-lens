# Testing

Run the pinned runtime suite with:

```sh
make bootstrap
make test-matrix
```

`make test` includes a reproducible parser fuzz smoke on each local Lua build.
Property 29 mutates short seeds in `tests/fuzz/corpus.lua`
and checks that the ELF header, dynamic-symbol, dynamic-tag, compile-response,
and source-dependency parsers return bounded result records for malformed input.
The seed and generator are deterministic so a failure can be reproduced from
the property name and reported input.

A separate coverage-guided run feeds bytes to the source scanner, compiler
response reader and bytecode-header parser. It retains mutations that reach
new Lua source-line transitions in those parsers. It never loads corpus bytes
as Lua code. Every runtime runs 200 mutations in `make test`; to run longer:

```sh
.deps/lua-5.4.8/bin/lua tests/fuzz/source_coverage.lua 10000 41
```

The arguments are mutation count and seed. Inputs are capped at 512 bytes and
the corpus at 128 entries. This checks Lua-level parser paths, not the native
interpreter or every possible input. Portable archive tests also cover native
headers and extraction boundaries. See [CI](ci.md) for the hosted matrix.

The pinned Neovim adapter integration can be run with `make test-neovim`. It
downloads official Linux x86-64 archives for Neovim 0.12.6 and 0.13.0, checks
their SHA-256 digests, then runs clean headless runtimepath and loader fixtures.

The OpenResty adapter integration can be run with `make test-openresty`. It
checks the pinned source archive's SHA-256 and detached signature, builds
OpenResty 1.31.9.1, then runs isolated HTTP worker fixtures with
`lua_code_cache` both on and off. It additionally needs GPG, Perl, `ldconfig`,
the C toolchain, and PCRE2, OpenSSL, and zlib development files. CI installs
these dependencies and requires this job before release packaging.


## Package and protocol checks

`make verify-release` rebuilds the Linux tarball and portable ZIP twice,
checks their hashes and compares bytes shared by both. It installs the Linux
archive under a temporary prefix, exercises the installed launchers, and
checks that uninstall leaves unrelated or locally edited files alone.

To validate actual CLI JSON on Linux, install the pinned Python dependencies
from `tests/schema-requirements.txt` in a virtual environment. From the
checkout, run:

```sh
python tests/test_report_schema.py --lua .deps/lua-5.4.8/bin/lua
python tests/test_observed_cli.py --lua .deps/lua-5.4.8/bin/lua --schema
```

The [LuaRocks fixture](luarocks.md) also installs the project's versioned
rockspec in an empty tree, loads each adapter, packs the installed rock,
uninstalls it and checks a clean reinstall. It needs no registry access.
