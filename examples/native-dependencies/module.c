#include "lua.h"

extern int lens_native_dependency_value(void);

int luaopen_demo(lua_State *L) {
  lua_newtable(L);
  lua_pushinteger(L, lens_native_dependency_value());
  lua_setfield(L, -2, "value");
  return 1;
}
