# Native module ABI demo

The demo builds LPeg against Lua 5.3 and 5.4, then checks a compatible build
and a mismatched build:

From a source checkout:

```sh
make bootstrap
make demo
```

The Lua 5.4 interpreter cannot load the LPeg 5.3 build because it imports
`lua_newuserdata`. Require Lens reports the selected file and ABI hint without
loading the module. The demo requires GCC, GNU `readelf`, and the pinned Lua
and LPeg sources fetched by `make bootstrap`.

Lua 5.4's [`lua_newuserdata` compatibility macro](https://www.lua.org/source/5.4/lua.h.html)
maps source code to `lua_newuserdatauv` when code is rebuilt against the 5.4
headers. It does not rewrite an existing binary's undefined import of
`lua_newuserdata`. The [Lua 5.4 C API](https://www.lua.org/manual/5.4/manual.html)
exports `lua_newuserdatauv`; a compatibility shim or another dependency could
still provide the old symbol, so Require Lens reports this evidence as a likely
mismatch rather than a proven failure.
