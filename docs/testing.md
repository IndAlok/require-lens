# Testing

Run the pinned runtime suite with:

```sh
make bootstrap
make test-matrix
```

`make test` includes a reproducible parser fuzz smoke on each local Lua build.
Property 29 mutates short seeds in [`tests/fuzz/corpus.lua`](../tests/fuzz/corpus.lua)
and checks that the ELF header, dynamic-symbol, dynamic-tag, compile-response,
and source-dependency parsers return bounded result records for malformed input.
The seed and generator are deterministic so a failure can be reproduced from
the property name and reported input.

This is a deterministic smoke fuzzer, not coverage-guided fuzzing. It does not
establish safety for arbitrary-size files or replace longer fuzz campaigns.
The portable archive tests separately exercise malformed native headers and
archive extraction boundaries. See [CI](ci.md) for the hosted matrix.

The pinned Neovim adapter integration can be run with `make test-neovim`. It
downloads official Linux x86-64 archives for Neovim 0.12.6 and 0.13.0, checks
their SHA-256 digests, then runs clean headless runtimepath and loader fixtures.

The OpenResty adapter integration can be run with `make test-openresty`. It
checks the pinned source archive's SHA-256 and detached signature, builds
OpenResty 1.31.9.1, then runs isolated HTTP worker fixtures with
`lua_code_cache` both on and off. It additionally needs GPG, Perl, `ldconfig`,
the C toolchain, and PCRE2, OpenSSL, and zlib development files. CI installs
these dependencies and requires this job before release packaging.
