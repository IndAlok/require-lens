# Nix and isolated environments

The flake pins nixpkgs and builds the Linux shell launcher for x86-64 and
ARM64. Its package check installs Require Lens into the Nix store, resolves a
fixture whose Lua files also live in the store, follows one static dependency,
and verifies that neither module body ran. It also runs the controlled LuaRocks
3.12.2 two-tree loader and trace fixture with the pinned Lua 5.4 toolchain.

Build and run it with a Lua interpreter from the same environment:

```sh
nix build
lua="$(nix develop --command sh -c 'command -v lua')"
nix run .# -- --lua "$lua" math
```

The development shell contains the tools for `make bootstrap`, `make build`,
and the existing test targets:

```sh
nix develop
make bootstrap
make test-matrix
```

The package does not choose an interpreter implicitly. Pass the exact Lua
binary used by the application. A Nix store path is not itself evidence of a
problem: isolated environments commonly keep interpreters and dependencies
consistent. Require Lens reports the effective runtime paths and static
candidate evidence; it does not evaluate Nix expressions, prove a closure is
complete, or establish that a native dependency will load.

This is a Linux package, not a NixOS module or a complete Nix dependency
analyzer. It currently inspects the module search paths and static Lua source
evidence available to the chosen runtime. It does not enumerate store
references, compare arbitrary Nix environments, inspect container namespaces,
or model every application's custom searchers. The flake check runs on Linux
x86-64 and ARM64; other combinations are not covered by this package. Its
LuaRocks fixture does not certify other LuaRocks releases or application
configurations.
