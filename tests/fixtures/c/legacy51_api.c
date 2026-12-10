#include <lua.h>
#include <lauxlib.h>

static int legacy_callback(lua_State *L) {
  (void)L;
  return 0;
}

int luaopen_legacy51_api(lua_State *L) {
  lua_getfenv(L, 1);
  (void)lua_setfenv(L, 1);
  (void)lua_equal(L, 1, 2);
  (void)lua_lessthan(L, 1, 2);
  (void)lua_objlen(L, 1);
  lua_call(L, 0, 0);
  (void)lua_pcall(L, 0, 0, 0);
  (void)lua_cpcall(L, legacy_callback, NULL);
  (void)lua_yield(L, 0);
  luaL_register(L, "legacy51_api", NULL);
  return 0;
}
