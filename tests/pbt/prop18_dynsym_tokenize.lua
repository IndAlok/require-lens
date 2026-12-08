local elf = require("elf")

local NAMES = {
  "luaopen_x", "luaopen_other", "lua_newuserdata", "lua_newuserdatauv",
  "luaopen_x@@V1", "luaopen_x@V2", "lua_newuserdata@@GLIBC_2.2.5",
  "unrelated", "foo", "",
}
local TYPES = { "FUNC", "NOTYPE", "OBJECT", "IFUNC", "TLS" }
local BINDS = { "GLOBAL", "WEAK", "LOCAL" }
local VIS = { "DEFAULT", "PROTECTED", "HIDDEN", "INTERNAL" }

local function bare_name(name)
  local at = name:find("@", 1, true)
  if at ~= nil then return name:sub(1, at - 1), name:sub(at) end
  return name, nil
end

local table_gen = {
  pick = function(rng)
    local rows = {}
    for _ = 1, rng:int(0, 15) do
      local name = rng:pick(NAMES)
      local ndx = rng:int(0, 1) == 0 and "UND" or tostring(rng:int(1, 20))
      rows[#rows + 1] = {
        num = #rows, value = rng:int(0, 0xFFFFFF), size = rng:int(0, 500),
        type = rng:pick(TYPES), bind = rng:pick(BINDS), vis = rng:pick(VIS),
        ndx = ndx, name = name,
      }
    end
    return rows
  end,
  shrink = function(value)
    local out = {}
    for i = 1, math.floor(#value / 2) do out[i] = value[i] end
    return { out }
  end,
}

local function render(rows)
  local lines = {
    "Symbol table '.dynsym' contains " .. #rows .. " entries:",
    "   Num:    Value          Size Type    Bind   Vis      Ndx Name",
  }
  for _, row in ipairs(rows) do
    lines[#lines + 1] = string.format("%6d: %016x %5d %-7s %-6s %-9s %3s %s",
      row.num, row.value, row.size, row.type, row.bind, row.vis, row.ndx, row.name)
  end
  lines[#lines + 1] = ""
  return table.concat(lines, "\n")
end

local wanted = { luaopen_x = true, lua_newuserdata = true, lua_newuserdatauv = true }

return {
  name = "property 18: readelf row tokenization round trip and exact filter",
  run = function(pbt)
    pbt.check("prop18", { table_gen }, 150, function(rows)
      local parsed = elf.parse_dynsyms({
        ok = true, status = 0, output = render(rows), truncated = false,
      }, wanted)
      assert(parsed.ok, "valid generated table rejected: " .. tostring(parsed.reason))
      local expected = {}
      for _, row in ipairs(rows) do
        local bare = bare_name(row.name)
        if wanted[bare] then
          expected[#expected + 1] = { row = row, bare = bare }
        end
      end
      assert(#parsed.rows == #expected, "filtered row count mismatch")
      for i, item in ipairs(expected) do
        local actual = parsed.rows[i]
        assert(actual.name == item.bare, "bare name mismatch")
        assert(actual.num == item.row.num and actual.size == item.row.size
          and actual.type == item.row.type and actual.bind == item.row.bind
          and actual.vis == item.row.vis and actual.ndx == item.row.ndx,
          "row fields did not round trip")
        local _, version = bare_name(item.row.name)
        assert(actual.version == version, "version suffix mismatch")
      end
    end)
  end,
}
