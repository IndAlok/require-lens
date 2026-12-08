#include <lua.h>
#include <lauxlib.h>

static int which(lua_State *L) {
  lua_pushliteral(L, "primary");
  return 1;
}

/* Stock loadfunc uses the part before the first hyphen. */
int luaopen_demo(lua_State *L) {
  lua_newtable(L);
  lua_pushcfunction(L, which);
  lua_setfield(L, -2, "which");
  return 1;
}
