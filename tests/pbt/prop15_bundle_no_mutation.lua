local util = require("util")

local function temp_file(contents)
  local path = os.tmpname()
  local handle = assert(io.open(path, "wb"))
  handle:write(contents)
  handle:close()
  return path
end

local keys = { "main", "resolver", "platform", "elf", "rules", "render", "util", "widget" }

return {
  name = "property 15: bundle never mutates package.loaded or package.preload",
  run = function(pbt, ctx)
    local lua_bin = ctx.lua_bin or (ctx.deps .. "/lua-5.4.8/bin/lua")
    local module_name = "widget"
    local log_path = os.tmpname()
    local marker_path = os.tmpname()
    os.remove(log_path)
    os.remove(marker_path)
    pbt.check("prop15", {
      pbt.int(0, 6), pbt.int(0, 6), pbt.int(0, 3), pbt.int(0, 3),
    }, 100, function(loaded_count, preload_count, use_preload_fn, module_kind)
      os.remove(log_path)
      os.remove(marker_path)
      local preseed_loaded, preseed_preload = {}, {}
      for i = 1, loaded_count do preseed_loaded[#preseed_loaded + 1] = keys[i] end
      for i = 1, preload_count do preseed_preload[#preseed_preload + 1] = keys[i] end
      local name = module_kind == 0 and module_name or ("widget" .. module_kind)
      local lines = {
        "local log_path = " .. string.format("%q", log_path),
        "local marker_path = " .. string.format("%q", marker_path),
        "local function log(text)",
        "  local h = io.open(log_path, 'a')",
        "  if h then h:write(text .. '\\n'); h:close() end",
        "end",
        "local function mark()",
        "  local h = io.open(marker_path, 'w')",
        "  if h then h:write('called'); h:close() end",
        "end",
        "local real_loaded, real_preload = package.loaded, package.preload",
      }
      for _, key in ipairs(preseed_loaded) do
        lines[#lines + 1] = "rawset(real_loaded, " .. string.format("%q", key)
          .. ", true)"
      end
      for i, key in ipairs(preseed_preload) do
        local value = use_preload_fn == 1 and "function() mark() end" or "true"
        lines[#lines + 1] = "rawset(real_preload, " .. string.format("%q", key)
          .. ", " .. value .. ")"
        if i > 0 then end
      end
      lines[#lines + 1] = "package.loaded = setmetatable({}, { __index = real_loaded,"
        .. " __newindex = function(_, k, v) log('loaded:' .. tostring(k));"
        .. " rawset(real_loaded, k, v) end })"
      lines[#lines + 1] = "package.preload = setmetatable({}, { __index = real_preload,"
        .. " __newindex = function(_, k, v) log('preload:' .. tostring(k));"
        .. " rawset(real_preload, k, v) end })"
      lines[#lines + 1] = "arg = { '--lua', " .. string.format("%q", lua_bin)
        .. ", " .. string.format("%q", name) .. " }"
      lines[#lines + 1] = "dofile(" .. string.format("%q", ctx.bundle) .. ")"
      local wrapper = temp_file(table.concat(lines, "\n") .. "\n")
      local command = "env -i LC_ALL=C PATH=/usr/bin:/bin LUA_PATH='' LUA_CPATH='' "
        .. util.shellquote(lua_bin) .. " -e " .. util.shellquote("dofile(" 
        .. string.format("%q", wrapper) .. ")") .. " >/dev/null 2>&1"
      os.execute(command)
      os.remove(wrapper)
      local handle = io.open(log_path, "r")
      local contents = handle and handle:read("*a") or ""
      if handle then handle:close() end
      assert(contents == "", "bundle mutated package.loaded/preload: " .. contents)
      local marker = io.open(marker_path, "r")
      assert(marker == nil, "a preload function was executed")
      if marker then marker:close() end
    end)
    os.remove(log_path)
    os.remove(marker_path)
  end,
}
