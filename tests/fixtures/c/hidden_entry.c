#include <lua.h>

__attribute__((visibility("hidden"))) int luaopen_demo(lua_State *L) {
  (void)L;
  return 0;
}

int luaopen_x(lua_State *L) {
  return luaopen_demo(L);
}
