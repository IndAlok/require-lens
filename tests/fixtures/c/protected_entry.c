#include <lua.h>

__attribute__((visibility("protected"))) int luaopen_demo(lua_State *L) {
  (void)L;
  return 0;
}
