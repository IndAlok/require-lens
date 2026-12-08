#include <lua.h>

int luaopen_reverse(lua_State *L) {
  (void)lua_newuserdatauv(L, 1, 0);
  return 1;
}
