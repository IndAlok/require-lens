local util = require("util")

local INIT_NAMES = {
  "LUA_INIT", "LUA_INIT_5_0", "LUA_INIT_5_1", "LUA_INIT_5_2", "LUA_INIT_5_3",
  "LUA_INIT_5_4", "LUA_INIT_5_5", "LUA_INIT_5_6", "LUA_INIT_5_7", "LUA_INIT_5_8",
  "LUA_INIT_5_9",
}
local PATH_NAMES = {
  "LUA_PATH", "LUA_CPATH", "LUA_PATH_5_3", "LUA_PATH_5_4", "LUA_PATH_5_5",
  "LUA_CPATH_5_3", "LUA_CPATH_5_4", "LUA_CPATH_5_5",
}

local function temp_file(contents)
  local path = os.tmpname()
  local handle = assert(io.open(path, "wb"))
  handle:write(contents)
  handle:close()
  return path
end

local function read_env(path)
  local result = {}
  local handle = io.open(path, "r")
  if handle == nil then return result end
  for line in handle:lines() do
    local at = line:find("=", 1, true)
    if at ~= nil then result[line:sub(1, at - 1)] = line:sub(at + 1) end
  end
  handle:close()
  return result
end

local value_gen = {
  pick = function(rng)
    local chars = "abcXYZ019 _-./$'`"
    local out = {}
    for _ = 1, rng:int(1, 18) do
      local at = rng:int(1, #chars)
      out[#out + 1] = chars:sub(at, at)
    end
    return table.concat(out)
  end,
  shrink = function() return { "x" } end,
}

return {
  name = "property 12: environment suppression and pass-through are exact",
  run = function(pbt, ctx)
    local lua_bin = ctx.lua_bin or (ctx.deps .. "/lua-5.4.8/bin/lua")
    local wrapper_body = table.concat({
      "#!/usr/bin/python3",
      "import os, sys",
      "with open(os.environ['RL_ENV_OUT'], 'w') as f:",
      "    for k, v in os.environ.items():",
      "        f.write(k + '=' + v + '\\n')",
      "os.execv(" .. string.format("%q", lua_bin) .. ", [" .. string.format("%q", lua_bin)
        .. "] + sys.argv[1:])",
      "",
    }, "\n")
    local wrapper = temp_file(wrapper_body)
    os.execute("chmod 700 " .. util.shellquote(wrapper))
    local out = os.tmpname()
    pbt.check("prop12", {
      pbt.int(0, #INIT_NAMES), pbt.int(0, #PATH_NAMES), value_gen,
    }, 100, function(init_count, path_count, value)
      local vars = {
        LC_ALL = "C", PATH = "/usr/bin:/bin", RL_ENV_OUT = out,
      }
      local expected_present = {}
      for i = 1, init_count do
        vars[INIT_NAMES[i]] = value .. "-init-" .. i
      end
      for i = 1, path_count do
        vars[PATH_NAMES[i]] = value .. "-path-" .. i
        expected_present[PATH_NAMES[i]] = vars[PATH_NAMES[i]]
      end
      vars.RL_EXTRA = value .. "-extra"
      expected_present.RL_EXTRA = vars.RL_EXTRA
      local parts = { "env", "-i" }
      for key, item in pairs(vars) do
        parts[#parts + 1] = util.shellquote(key .. "=" .. item)
      end
      parts[#parts + 1] = util.shellquote(ctx.launcher)
      parts[#parts + 1] = util.shellquote("--lua")
      parts[#parts + 1] = util.shellquote(wrapper)
      parts[#parts + 1] = util.shellquote("math")
      local command = table.concat(parts, " ") .. " >/dev/null 2>&1"
      os.execute(command)
      local actual = read_env(out)
      for i = 1, init_count do
        assert(actual[INIT_NAMES[i]] == nil, INIT_NAMES[i] .. " leaked into the child")
      end
      for key, expected in pairs(expected_present) do
        assert(actual[key] == expected, "environment value changed for " .. key)
      end
    end)
    os.remove(wrapper)
    os.remove(out)
  end,
}
