local elf = require("elf")

local function make_header(class, enc, ident_version, e_type, machine)
  local endian = enc == 1 and "<" or ">"
  return "\127ELF" .. string.char(class, enc, ident_version, 0) .. string.rep("\0", 8)
    .. string.pack(endian .. "I2I2", e_type, machine)
end

local self_id = elf.identify(make_header(2, 1, 1, 3, 62))

return {
  name = "property 17: ELF identity classification is total and ordered",
  run = function(pbt)
    local bytes_gen = pbt.bytes(24)
    pbt.check("prop17", {
      pbt.int(1, 5), bytes_gen, pbt.int(0, 3), pbt.int(0, 300),
    }, 200, function(shape, random, variant, machine)
      local bytes
      if shape == 1 then
        bytes = "XXXX" .. random
      elseif shape == 2 then
        if variant == 0 then
          bytes = "\127ELF" .. random:sub(1, 10)
        elseif variant == 1 then
          bytes = make_header(3, 1, 1, 3, 62)
        elseif variant == 2 then
          bytes = make_header(2, 3, 1, 3, 62)
        else
          bytes = make_header(2, 1, 2, 3, 62)
        end
      elseif shape == 3 then
        if variant == 0 then
          bytes = make_header(1, 1, 1, 3, 62)
        elseif variant == 1 then
          bytes = make_header(2, 2, 1, 3, 62)
        elseif variant == 2 then
          bytes = make_header(2, 1, 1, 3, machine == 62 and 63 or machine)
        else
          bytes = make_header(1, 2, 1, 3, machine == 62 and 63 or machine)
        end
      elseif shape == 4 then
        bytes = make_header(2, 1, 1, variant + 4, 62)
      else
        bytes = make_header(2, 1, 1, 3, 62)
      end

      local unpack_called = false
      local real_unpack = string.unpack
      string.unpack = function(...)
        unpack_called = true
        return real_unpack(...)
      end
      local id = elf.identify(bytes)
      string.unpack = real_unpack
      if shape == 1 then
        assert(id.kind == "not_elf", "non-ELF bytes classified as ELF")
      elseif shape == 2 then
        assert(id.kind == "malformed", "malformed header accepted")
      else
        assert(id.kind == "ok", "well-formed header rejected")
        assert(unpack_called, "e_type/e_machine were not decoded")
      end
      if shape ~= 3 and shape ~= 4 and shape ~= 5 then
        assert(not unpack_called, "decoded fields before validating identification")
      end
      if shape == 3 then
        local comparison = elf.compare_identity(id, self_id)
        assert(not comparison.matches, "mismatched header accepted as identical")
      elseif shape == 4 then
        local comparison = elf.compare_identity(id, self_id)
        assert(comparison.matches and not comparison.is_dyn, "non-ET_DYN not flagged")
      elseif shape == 5 then
        local comparison = elf.compare_identity(id, self_id)
        assert(comparison.matches and comparison.is_dyn, "matching ET_DYN rejected")
      end
    end)
  end,
}
