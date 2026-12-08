local elf = require("elf")

local BINDS = { "GLOBAL", "WEAK", "LOCAL" }
local TYPES = { "FUNC", "IFUNC", "NOTYPE", "OBJECT" }
local VIS = { "DEFAULT", "PROTECTED", "HIDDEN", "INTERNAL" }
local NDX = { "UND", "ABS", "1", "12" }
local VERSIONS = { nil, nil, "@@V1", "@V2" }

local row_gen = {
  pick = function(rng)
    return {
      num = 1, value = "0", size = 10, type = rng:pick(TYPES),
      bind = rng:pick(BINDS), vis = rng:pick(VIS), ndx = rng:pick(NDX),
      name = "luaopen_x", version = rng:pick(VERSIONS),
    }
  end,
  shrink = function()
    return { { num = 1, value = "0", size = 10, type = "FUNC",
      bind = "GLOBAL", vis = "DEFAULT", ndx = "1", name = "luaopen_x" } }
  end,
}

local function expected(row)
  if row.ndx == "UND" then return "undefined" end
  if (row.bind == "GLOBAL" or row.bind == "WEAK") and row.type == "FUNC"
    and (row.vis == "DEFAULT" or row.vis == "PROTECTED") and row.version == nil then
    return "ok_entry"
  end
  return "unusual_entry"
end

local function render(rows)
  local lines = {
    "Symbol table '.dynsym' contains " .. #rows .. " entries:",
    "   Num:    Value          Size Type    Bind   Vis      Ndx Name",
  }
  for i, row in ipairs(rows) do
    local name = row.name .. (row.version or "")
    lines[#lines + 1] = string.format("%6d: %016x %5d %-7s %-6s %-9s %3s %s",
      i - 1, tonumber(row.value), row.size, row.type, row.bind, row.vis, row.ndx, name)
  end
  lines[#lines + 1] = ""
  return table.concat(lines, "\n")
end

local noise_gen = {
  pick = function(rng)
    local out = {}
    for _ = 1, rng:int(0, 8) do
      out[#out + 1] = { name = rng:pick({ "noise_a", "noise_b", "luaopen_other" }) }
    end
    return out
  end,
  shrink = function() return { {} } end,
}

return {
  name = "property 19: symbol classification is total and stripping-invariant",
  run = function(pbt)
    pbt.check("prop19", { row_gen, noise_gen }, 200, function(row, noise)
      assert(elf.classify_symbol(row) == expected(row), "row classification mismatch")

      local rows = { row }
      for _, item in ipairs(noise) do
        rows[#rows + 1] = {
          num = #rows, value = "0", size = 0, type = "NOTYPE", bind = "LOCAL",
          vis = "DEFAULT", ndx = "1", name = item.name,
        }
      end
      local parsed = elf.parse_dynsyms({
        ok = true, status = 0, output = render(rows),
      }, { luaopen_x = true })
      assert(parsed.ok, "generated table rejected")
      local wanted_rows = {}
      for _, parsed_row in ipairs(parsed.rows) do
        if parsed_row.name == "luaopen_x" then wanted_rows[#wanted_rows + 1] = parsed_row end
      end
      assert(#wanted_rows == 1, "wanted row was filtered")
      assert(elf.classify_symbol(wanted_rows[1]) == expected(row),
        "classification changed after stripping unrelated rows")
      assert(elf.find_entry(parsed.rows, "luaopen_x").status
        == (expected(row) == "ok_entry" and "ok" or expected(row) == "unusual_entry"
          and "unusual" or "undefined"), "entry status mismatch")
    end)
  end,
}
