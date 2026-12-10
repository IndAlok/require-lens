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
local imports, seen_imports = {}, {}
for _, group in ipairs({ rules.ABI_RULES, rules.ABI_API_RULES }) do
  for _, rule in ipairs(group) do
    if not seen_imports[rule.import] then
      seen_imports[rule.import] = true
      imports[#imports + 1] = rule.import
    end
  end
end

return {
  name = "property 21: ABI evidence follows symbols, bindings, runtimes, and paths",
  run = function(pbt)
    pbt.check("prop21", {
      pbt.oneof({ "GLOBAL", "WEAK", "LOCAL" }),
      pbt.oneof(imports),
      pbt.oneof(labels),
      pbt.oneof({ "Lua 5.1", "Lua 5.2", "Lua 5.3", "Lua 5.4", "Lua 5.5" }),
      pbt.oneof({ "PUC Lua", "LuaJIT" }),
    }, 300, function(binding, import_name, label, version, family)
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
      local report = rules.diagnose(ctx, resolution, adapter, {
        self_id = self_id, family = family,
      })
      local abi = false
      for _, finding in ipairs(report.findings) do
        if finding.code == "ABI_IMPORT_HINT" then abi = true end
      end
      local expected = false
      if binding == "GLOBAL" then
        for _, rule in ipairs(rules.ABI_RULES) do
          if rule.import == import_name and rule.versions[version] then expected = true end
        end
        if family == "PUC Lua" then
          for _, rule in ipairs(rules.ABI_API_RULES) do
            if rule.import == import_name and rule.versions[version] then expected = true end
          end
        end
      end
      assert(abi == expected, "ABI rule fired for the wrong token/binding/label")
    end)
  end,
}
