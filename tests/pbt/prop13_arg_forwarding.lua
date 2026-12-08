local util = require("util")

local function temp_file(contents)
  local path = os.tmpname()
  local handle = assert(io.open(path, "wb"))
  handle:write(contents)
  handle:close()
  return path
end

local arg_gen = {
  pick = function(rng)
    local out = {}
    for _ = 1, rng:int(0, 8) do
      local bytes = {}
      for _ = 1, rng:int(0, 14) do
        bytes[#bytes + 1] = string.char(rng:int(1, 255))
      end
      out[#out + 1] = table.concat(bytes)
    end
    return out
  end,
  shrink = function(value)
    local out = {}
    for i = 1, math.floor(#value / 2) do out[i] = value[i] end
    return { out }
  end,
}

local reserved = {
  ["--help"] = true, ["-h"] = true, ["--version"] = true,
  ["--lua"] = true, ["--format"] = true,
}

return {
  name = "property 13: launcher forwards arguments byte-exactly",
  run = function(pbt, ctx)
    local lua_bin = ctx.lua_bin or (ctx.deps .. "/lua-5.4.8/bin/lua")
    local wrapper_body = table.concat({
      "#!/usr/bin/python3",
      "import os, sys",
      "with open(os.environ['RL_ARGV_OUT'], 'w') as f:",
      "    for a in sys.argv[1:]:",
      "        f.write(os.fsencode(a).hex() + '\\n')",
      "os.execv(" .. string.format("%q", lua_bin) .. ", [" .. string.format("%q", lua_bin)
        .. "] + sys.argv[1:])",
      "",
    }, "\n")
    local wrapper = temp_file(wrapper_body)
    os.execute("chmod 700 " .. util.shellquote(wrapper))
    local out = os.tmpname()
    pbt.check("prop13", { arg_gen }, 100, function(extra)
      for _, value in ipairs(extra) do
        if reserved[value] then return end
      end
      local parts = {
        "env", "-i", "LC_ALL=C", "PATH=/usr/bin:/bin",
        util.shellquote("RL_ARGV_OUT=" .. out),
        util.shellquote(ctx.launcher), util.shellquote("--lua"),
        util.shellquote(wrapper),
      }
      for _, value in ipairs(extra) do
        parts[#parts + 1] = util.shellquote(value)
      end
      os.execute(table.concat(parts, " ") .. " >/dev/null 2>&1")
      local lines = {}
      local handle = io.open(out, "r")
      assert(handle ~= nil, "argument recorder did not run")
      for line in handle:lines() do lines[#lines + 1] = line end
      handle:close()
      assert(#lines == 5 + #extra, "argument count changed")
      assert(util.unhex(lines[4]) == "--lua", "wrapper argument layout changed")
      assert(util.unhex(lines[5]) == wrapper, "interpreter argument changed")
      for i, value in ipairs(extra) do
        assert(util.unhex(lines[5 + i]) == value, "argument " .. i .. " changed")
      end
    end)
    os.remove(wrapper)
    os.remove(out)
  end,
}
