local elf = require("elf")

local tuple_gen = {
  pick = function(rng)
    return {
      class = rng:int(1, 2), enc = rng:int(1, 2),
      e_type = rng:int(0, 65535), machine = rng:int(0, 300),
    }
  end,
  shrink = function(value)
    return { { class = 1, enc = 1, e_type = 0, machine = 0 } }
  end,
}

local function make_header(class, enc, ident_version, e_type, machine)
  local function u16(value)
    local low, high = value % 256, math.floor(value / 256)
    if enc == 1 then return string.char(low, high) end
    return string.char(high, low)
  end
  return "\127ELF" .. string.char(class, enc, ident_version, 0) .. string.rep("\0", 8)
    .. u16(e_type) .. u16(machine)
end

return {
  name = "property 16: ELF header decode round trip",
  run = function(pbt)
    pbt.check("prop16", { tuple_gen }, 200, function(tuple)
      local bytes = make_header(tuple.class, tuple.enc, 1, tuple.e_type, tuple.machine)
      assert(#bytes == 20)
      local id = elf.identify(bytes)
      assert(id.kind == "ok", "valid header rejected: " .. tostring(id.reason))
      assert(id.class == tuple.class and id.enc == tuple.enc)
      assert(id.e_type == tuple.e_type, "e_type did not round trip")
      assert(id.e_machine == tuple.machine, "e_machine did not round trip")
    end)
  end,
}
