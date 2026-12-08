#include <lua.h>

extern int luaopen_demo(lua_State *L);

int luaopen_x(lua_State *L) {
  return luaopen_demo(L);
}
