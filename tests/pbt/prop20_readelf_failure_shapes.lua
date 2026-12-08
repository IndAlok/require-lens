local elf = require("elf")
local rules = require("rules")

return {
  name = "property 20: readelf failure shapes are never mistaken for evidence",
  run = function(pbt)
    local text = pbt.bytes(80)
    pbt.check("prop20", { pbt.int(1, 3), text }, 100, function(shape, noise)
      local result
      if shape == 1 then
        result = { ok = false, status = 1, output = noise, truncated = false }
      elseif shape == 2 then
        result = {
          ok = true, status = 0, truncated = false,
          output = "readelf: Warning: " .. noise:gsub("\n", " ") .. "\n",
        }
      else
        result = {
          ok = true, status = 0, truncated = false,
          output = noise:gsub("\n", " ") .. "\n",
        }
      end
      local parsed = elf.parse_dynsyms(result, { luaopen_x = true })
      assert(parsed.ok == false, "failure shape " .. shape .. " produced a symbol table")
      assert(rules.outcome_of({
        selection = "established", unknown_symbols = true,
      }) == "uncertain", "unknown symbols did not produce uncertainty")
    end)

    local truncated = elf.parse_dynsyms({
      ok = false, status = nil, truncated = true, output = "",
      error = "captured output exceeded the 2097152 byte budget",
    }, {})
    assert(truncated.ok == false, "truncated readelf output was accepted")
  end,
}
