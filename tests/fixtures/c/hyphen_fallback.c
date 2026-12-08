#include <lua.h>
#include <lauxlib.h>

static int which(lua_State *L) {
  lua_pushliteral(L, "fallback");
  return 1;
}

/* Compatibility spelling from the part after the first hyphen. */
int luaopen_core(lua_State *L) {
  lua_newtable(L);
  lua_pushcfunction(L, which);
  lua_setfield(L, -2, "which");
  return 1;
}
