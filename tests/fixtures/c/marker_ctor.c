#include <stdio.h>
#include <stdlib.h>

__attribute__((constructor)) static void write_marker(void) {
  const char *path = getenv("RL_NATIVE_MARKER");
  if (path != NULL) {
    FILE *handle = fopen(path, "w");
    if (handle != NULL) {
      fputs("constructor ran\n", handle);
      fclose(handle);
    }
  }
}

int luaopen_marker(void *L) {
  (void)L;
  return 0;
}
