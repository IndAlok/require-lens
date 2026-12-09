local resolver = require("resolver")
local runtime = require("runtime")
local util = require("util")

local names = { "a", "a.b", "foo-bar", "x_y", "a.b.c" }
local versions = { "5.1.5", "5.2.4", "5.3.6", "5.4.8", "5.5.1", "luajit-2.1" }

local function split_semicolons(value)
  local parts, start = {}, 1
  while true do
    local at = value:find(";", start, true)
    if at == nil then parts[#parts + 1] = value:sub(start); break end
    parts[#parts + 1] = value:sub(start, at - 1)
    start = at + 1
  end
  return parts
end

local function safe_path(suffix)
  local parts = split_semicolons(suffix)
  for i, part in ipairs(parts) do
    if part ~= "" then
      parts[i] = "./__rl_pbt_no_such_dir_9f3a/" .. part
    end
  end
  return table.concat(parts, ";")
end

local function oracle_trace(lua_bin, name, path)
  local script
  if lua_bin:match("lua%-5%.1") then
    script = string.format(
      "package.path=%q; package.cpath=''; local r=package.loaders[2](%q); "
        .. "if type(r)=='string' then io.write(r) else io.write('FOUND\\n') end",
      path, name)
  else
    script = string.format(
      "local p,e=package.searchpath(%q,%q); if p then io.write('FOUND\\n') else io.write(tostring(e)) end",
      name, path)
  end
  local command = "LC_ALL=C " .. util.shellquote(lua_bin) .. " -e "
    .. util.shellquote(script)
  local output
  local opened, pipe = pcall(io.popen, command .. " 2>&1", "r")
  if opened and pipe ~= nil then
    output = pipe:read("*a")
    pipe:close()
  else
    local temporary = os.tmpname()
    os.execute(command .. " > " .. util.shellquote(temporary) .. " 2>&1")
    local handle = assert(io.open(temporary, "rb"))
    output = handle:read("*a")
    handle:close()
    os.remove(temporary)
  end
  local trace = {}
  for entry in output:gmatch("no file '(.-)'") do
    trace[#trace + 1] = entry
  end
  return trace, output
end

return {
  name = "property 05: resolver equals package.searchpath trace",
  run = function(pbt, ctx)
    local suffix_gen = {
      pick = function(rng)
        local chars = "ab;?.-/x%"
        local out = {}
        for _ = 1, rng:int(0, 24) do
          local at = rng:int(1, #chars)
          out[#out + 1] = chars:sub(at, at)
        end
        return table.concat(out)
      end,
      shrink = function(value) return { value:sub(1, math.floor(#value / 2)) } end,
    }
    pbt.check("prop05", { pbt.oneof(names), suffix_gen }, 100, function(name, suffix)
      local path = safe_path(suffix)
      for _, version in ipairs(versions) do
        local lua_bin = ctx.lua_bins[version]
        local expected, raw = oracle_trace(lua_bin, name, path)
        local name_path = resolver.to_path(name, "/")
        local profile = version == "luajit-2.1"
          and runtime.for_version("LuaJIT 2.1") or runtime.for_version("Lua " .. version:sub(1, 3))
        local resolution = resolver.resolve({
          name = name, name_path = name_path, root_name = name:match("^([^.]+)"),
          is_dotted = name:find(".", 1, true) ~= nil, version = profile.version, profile = profile,
          path = path, cpath = "",
          config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
          loaded = {}, preload = {}, searchers_ok = true,
        }, { classify = function() return { kind = "missing", blocks = false } end })
        local actual = {}
        for _, candidate in ipairs(resolution.candidates) do
          if candidate.stage == "lua" then actual[#actual + 1] = candidate.path end
        end
        assert(#actual == #expected,
          "version " .. version .. " trace length " .. #actual .. " ~= " .. #expected
            .. "\n" .. raw)
        for i = 1, #expected do
          assert(actual[i] == expected[i],
            "version " .. version .. " trace[" .. i .. "] " .. tostring(actual[i])
              .. " ~= " .. tostring(expected[i]) .. "\n" .. raw)
        end
      end
    end)
  end,
}
