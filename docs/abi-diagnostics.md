# Native Lua API hints

Require Lens checks a selected ELF module's strong undefined imports against a
small, versioned set of PUC Lua API symbols. A matching import is a hypothesis
about a possible API mismatch. It does not identify the headers used to build
the module or prove that loading will fail: a linked dependency, compatibility
library, or custom runtime may provide the symbol.

The current inventory is deliberately limited to API names whose stock export
history was checked in the pinned upstream headers and compiled libraries used
by the test matrix.

| Import | PUC Lua profiles where the stock export is absent | Source history |
| --- | --- | --- |
| `lua_getfenv`, `lua_setfenv` | 5.2–5.5 | The function-environment API was removed in 5.2. |
| `lua_cpcall` | 5.2–5.5 | 5.2 and 5.3 headers provide a source compatibility macro, not the old exported function. |
| `lua_equal`, `lua_lessthan` | 5.2–5.5 | Rebuilt calls use `lua_compare`. |
| `lua_objlen` | 5.2–5.5 | Rebuilt calls use `lua_rawlen`. |
| `lua_call`, `lua_pcall`, `lua_yield` | 5.2–5.5 | Rebuilt calls use `lua_callk`, `lua_pcallk`, and `lua_yieldk`. |
| `luaL_register` | 5.2–5.5 | 5.2 and 5.3 define it as a source macro over `luaL_openlib`; the 5.1 binary symbol is absent. |
| `luaL_openlib` | 5.4–5.5 | This auxiliary-library export was removed in 5.4. |
| `lua_getuservalue`, `lua_setuservalue` | 5.1, 5.4–5.5 | These APIs are present in 5.2–5.3. In 5.4–5.5, source macros map them to indexed user-value functions. |
| `lua_resetthread` | 5.1–5.3, 5.5 | The function is present in 5.4; 5.5 maps rebuilt calls to `lua_closethread`. |
| `lua_newuserdata` | 5.4–5.5 | The 5.4 compatibility macro maps rebuilt source to `lua_newuserdatauv`; it cannot change an existing binary import. |
| `lua_newuserdatauv` | 5.1–5.3 and LuaJIT 2.1 | This function was introduced in PUC Lua 5.4. |

The analyzer reports only imports present as strong undefined symbols in the
selected file's own dynamic symbol table. It does not resolve `DT_NEEDED`
providers or prove what the active dynamic loader will find. A matching hint
keeps the result uncertain and says to inspect providers before rebuilding.
Weak imports and defined symbols do not trigger these rules.

## Limits

This inventory is not a complete Lua C API database or ABI checker. In
particular, a symbol may keep the same name while its declaration changes. The
current inventory does not infer the caller's ABI from `lua_resume`, `lua_dump`,
`lua_version`, or `lua_newstate` imports. Their declarations vary across the
supported upstream headers, but the dynamic symbol name alone does not encode
the caller's function type. Build options can also change compatibility
macros, data representations, or available exports.

Source compatibility applies when code is compiled again against compatible
headers. It does not rewrite a prebuilt module's undefined symbol or establish
binary compatibility. Require Lens does not infer an exact header release from
one import.

Default static inspection reads symbol metadata only. It does not load the
module or its dependencies. Linux symbol inspection uses bounded GNU `readelf`
output; other backends expose their own reported capabilities.

## Embedded LuaJIT modules

LuaJIT can load a module whose shared library exports `luaJIT_BC_name` data
instead of a `luaopen_name` function. The ELF inspector reports a matching
public data symbol without reading or executing its payload. This applies to
direct C candidates and the first readable root library for a dotted name.

LuaJIT's preload searcher also looks in the process-global symbol scope when
the public registration is nil. A static report cannot rule this out from the
module search paths. Use a cooperative probe in the initialized application
to distinguish its preload searcher from a filesystem searcher. See
[LuaJIT's bytecode options](https://luajit.org/running.html) and the
[pinned package loader](https://github.com/LuaJIT/LuaJIT/blob/b82d612fe6d4d9901e63cb9fb9d7ddd201b03180/src/lib_package.c).

## Evidence and references

The rules are checked against actual headers and static libraries for PUC Lua
5.1.5, 5.2.4, 5.3.6, 5.4.8, and 5.5.1, plus LuaJIT 2.1. The compiled C fixtures
in `tests/fixtures/c/` and acceptance case R26 verify imports from multiple
header releases against the target runtime profiles. Run `make test-matrix`.

- [PUC Lua 5.1 `lua.h`](https://www.lua.org/source/5.1/lua.h.html) and [`lauxlib.h`](https://www.lua.org/source/5.1/lauxlib.h.html)
- [PUC Lua 5.2 `lua.h`](https://www.lua.org/source/5.2/lua.h.html), [`luaconf.h`](https://www.lua.org/source/5.2/luaconf.h.html), and [`lauxlib.h`](https://www.lua.org/source/5.2/lauxlib.h.html)
- [PUC Lua 5.3 `lua.h`](https://www.lua.org/source/5.3/lua.h.html), [`luaconf.h`](https://www.lua.org/source/5.3/luaconf.h.html), and [`lauxlib.h`](https://www.lua.org/source/5.3/lauxlib.h.html)
- [PUC Lua 5.4 `lua.h`](https://www.lua.org/source/5.4/lua.h.html), [`luaconf.h`](https://www.lua.org/source/5.4/luaconf.h.html), and [`lauxlib.h`](https://www.lua.org/source/5.4/lauxlib.h.html)
- [PUC Lua 5.5 `lua.h`](https://www.lua.org/source/5.5/lua.h.html), [`luaconf.h`](https://www.lua.org/source/5.5/luaconf.h.html), and [`lauxlib.h`](https://www.lua.org/source/5.5/lauxlib.h.html)
- [LuaJIT extensions](https://luajit.org/extensions.html)
