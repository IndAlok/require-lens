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
