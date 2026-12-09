local elf = require("elf")
local rules = require("rules")
local fake = require("fake_platform")

local function header(e_type, machine)
  local function u16(value)
    local low, high = value % 256, math.floor(value / 256)
    return string.char(low, high)
  end
  return "\127ELF" .. string.char(2, 1, 1, 0) .. string.rep("\0", 8)
    .. u16(e_type or 3) .. u16(machine or 62)
end
local self_id = elf.identify(header())

local function dynsym(binding, import_name)
  return table.concat({
    "Symbol table '.dynsym' contains 3 entries:",
    "   Num:    Value          Size Type    Bind   Vis      Ndx Name",
    "     0: 0000000000000000     0 NOTYPE  LOCAL  DEFAULT  UND ",
    "     1: 0000000000001000    10 FUNC    GLOBAL DEFAULT   10 luaopen_lpeg",
    "     2: 0000000000000000     0 NOTYPE  " .. string.format("%-6s", binding)
      .. " DEFAULT  UND " .. import_name,
    "",
  }, "\n")
end

local labels = {
  "modules/5.3/lpeg.so", "modules/5.4/lpeg.so", "old/lpeg-1.0.so",
  "new/lpeg-2.0.so", "misleading/Lua 5.4/lpeg.so", "plain/lpeg.so",
}

return {
  name = "property 21: ABI rules ignore weak imports and path labels",
  run = function(pbt)
    pbt.check("prop21", {
      pbt.oneof({ "GLOBAL", "WEAK", "LOCAL" }),
      pbt.oneof({ "lua_newuserdata", "lua_newuserdatauv" }),
      pbt.oneof(labels),
      pbt.oneof({ "Lua 5.3", "Lua 5.4", "Lua 5.5" }),
    }, 100, function(binding, import_name, label, version)
      local path = "/tmp/" .. label
      local resolution = {
        selected_kind = "selected",
        selected = { stage = "c", path = path },
        winner = {
          stage = "c", path = path, template_index = 1,
          class = { kind = "regular", readable = true, blocks = false, size = 200 },
        },
        candidates = { { stage = "c", path = path, state = "selected" } },
        limits = {}, relevant_limits = {},
        entry_point = "luaopen_lpeg", fallback_entry_point = nil,
      }
      local adapter = fake.new({
        headers = { [path] = header() },
        readelf = { [path] = { ok = true, status = 0, output = dynsym(binding, import_name) } },
      })
      local ctx = {
        name = "lpeg", version = version, executable = "/x", path = "", cpath = "",
        config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
        loaded = {}, preload = {},
      }
      local report = rules.diagnose(ctx, resolution, adapter, { self_id = self_id })
      local abi = false
      for _, finding in ipairs(report.findings) do
        if finding.code == "ABI_IMPORT_HINT" then abi = true end
      end
      local expected = binding == "GLOBAL"
        and ((version ~= "Lua 5.3" and import_name == "lua_newuserdata")
          or (version == "Lua 5.3" and import_name == "lua_newuserdatauv"))
      assert(abi == expected, "ABI rule fired for the wrong token/binding/label")
    end)
  end,
}
