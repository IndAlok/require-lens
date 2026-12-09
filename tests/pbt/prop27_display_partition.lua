local util = require("util")

local pieces = {
  pick = function(rng)
    local out = {}
    for _ = 1, rng:int(0, 30) do
      local kind = rng:int(1, 7)
      if kind == 1 then
        out[#out + 1] = string.char(rng:int(0, 31))
      elseif kind == 2 then
        out[#out + 1] = string.char(rng:int(32, 126))
      elseif kind == 3 then
        out[#out + 1] = string.char(127)
      elseif kind == 4 then
        out[#out + 1] = string.char(rng:int(128, 191))
      elseif kind == 5 then
        out[#out + 1] = string.char(rng:int(194, 223), rng:int(128, 191))
      elseif kind == 6 then
        out[#out + 1] = string.char(0xE2, 0x80, rng:int(0xAA, 0xAE))
      else
        out[#out + 1] = string.char(0xF0, 0x9F, rng:int(0x98, 0x9F), rng:int(0x80, 0xBF))
      end
    end
    return table.concat(out)
  end,
  shrink = function(value) return { value:sub(1, math.floor(#value / 2)) } end,
}

local function is_bidi(cp)
  return (cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2066 and cp <= 0x2069)
end

return {
  name = "property 27: display escaping is a total non-overlapping partition",
  run = function(pbt)
    pbt.check("prop27", { pieces }, 200, function(value)
      local rendered = util.to_display(value)
      assert(util.is_valid_utf8(rendered), "display output is not valid UTF-8")
      for byte_index = 1, #rendered do
        local byte = rendered:byte(byte_index)
        assert(byte > 31 and byte ~= 127, "raw control byte leaked")
      end

      local rebuilt = {}
      local i = 1
      while i <= #rendered do
        local b = rendered:byte(i)
        if b == 92 then
          local kind = rendered:sub(i + 1, i + 1)
          if kind == "x" then
            rebuilt[#rebuilt + 1] = string.char(tonumber(rendered:sub(i + 2, i + 3), 16))
            i = i + 4
          elseif kind == "u" then
            local cp = tonumber(rendered:sub(i + 2, i + 5), 16)
            assert(cp <= 0x9F or is_bidi(cp),
              "escaped codepoint is neither a C1 nor a bidi control")
            if cp < 0x80 then
              rebuilt[#rebuilt + 1] = string.char(cp)
            elseif cp < 0x800 then
              rebuilt[#rebuilt + 1] = string.char(0xC0 + math.floor(cp / 0x40),
                0x80 + cp % 0x40)
            else
              rebuilt[#rebuilt + 1] = string.char(0xE0 + math.floor(cp / 0x1000),
                0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
            end
            i = i + 6
          elseif kind == "\\" then
            rebuilt[#rebuilt + 1] = "\\"
            i = i + 2
          else
            error("unexpected escape in display output")
          end
        else
          rebuilt[#rebuilt + 1] = rendered:sub(i, i)
          i = i + 1
        end
      end
      local plain = table.concat(rebuilt)
      assert(plain == value, "escaped and passed-through bytes did not partition input")
    end)
  end,
}
