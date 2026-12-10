#include <lua.h>

int luaopen_legacy54_resetthread(lua_State *L) {
  lua_State *thread = lua_newthread(L);
  (void)lua_resetthread(thread);
  return 0;
}
