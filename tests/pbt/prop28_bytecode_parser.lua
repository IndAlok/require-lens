local bytecode = require("bytecode")
local runtime = require("runtime")

local function accepted(result)
  assert(type(result) == "table" and type(result.kind) == "string",
    "parser returned a malformed result")
  assert(result.kind == "source" or result.kind == "unavailable"
    or result.kind == "incompatible" or result.kind == "compatible",
    "parser returned an unknown classification")
end

return {
  name = "property 28: bounded bytecode parser is total on arbitrary prefixes",
  run = function(pbt)
    local profile = assert(runtime.detect(_VERSION, rawget(_G, "jit"), math))
    profile.bytecode_reference = string.dump(function() return true end)
    if profile.family == "LuaJIT" then profile.ffi_available = true end
    local puc = {
      family = "PUC Lua", minor = 4, version = "Lua 5.4",
      bytecode_reference = "\27LuaT\0\25\147\13\10\26\10"
        .. string.char(4, 8, 8) .. string.rep("\0", 16),
    }
    local jit = {
      family = "LuaJIT", version = "LuaJIT 2.1",
      bytecode_reference = "\27LJ\2\8\1x", ffi_available = true,
    }
    pbt.check("prop28", { pbt.bytes(64) }, 300, function(bytes)
      accepted(bytecode.inspect(bytes, #bytes, profile))
      accepted(bytecode.inspect(bytes, #bytes, puc))
      accepted(bytecode.inspect(bytes, #bytes, jit))
    end)
  end,
}
