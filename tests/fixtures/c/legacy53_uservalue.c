#include <lua.h>

int luaopen_legacy53_uservalue(lua_State *L) {
  (void)lua_newuserdata(L, 1);
  lua_getuservalue(L, -1);
  lua_setuservalue(L, -1);
  return 0;
}
