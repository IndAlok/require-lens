rockspec_format = "3.0"
package = "require-lens"
version = "2.0.0-1"
source = {
   url = "git+https://github.com/IndAlok/require-lens.git",
   tag = "v2.0.0",
}
description = {
   summary = "Inspect and trace Lua module loading in a running application",
   homepage = "https://github.com/IndAlok/require-lens",
   license = "MIT",
}
dependencies = { "lua >= 5.1, < 5.6" }
build = {
   type = "builtin",
   modules = {
      require_lens = "src/diagnostics.lua",
      ["require_lens.adapters.fennel_cache"] = "examples/adapters/fennel_cache.lua",
      ["require_lens.adapters.luarocks_loader"] = "examples/adapters/luarocks_loader.lua",
      ["require_lens.adapters.neovim"] = "examples/adapters/neovim.lua",
      ["require_lens.adapters.openresty"] = "examples/adapters/openresty.lua",
   },
   copy_directories = { "rock-doc" },
}
