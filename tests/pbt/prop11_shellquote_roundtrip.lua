local util = require("util")

local any_byte = {
  pick = function(rng)
    local out = {}
    for _ = 1, rng:int(0, 30) do
      out[#out + 1] = string.char(rng:int(1, 255))
    end
    return table.concat(out)
  end,
  shrink = function(value) return { value:sub(1, math.floor(#value / 2)) } end,
}

local hostile_alphabet = "ab '\"$`\\\t\n-"
local hostile = {
  pick = function(rng)
    local out = {}
    for _ = 1, rng:int(0, 24) do
      local at = rng:int(1, #hostile_alphabet)
      out[#out + 1] = hostile_alphabet:sub(at, at)
    end
    return table.concat(out)
  end,
  shrink = function(value) return { value:sub(1, math.floor(#value / 2)) } end,
}

local fixed = {
  "plain", "two words", "single'quote", 'double"quote', "$dollar", "`backtick`",
  "-leading-hyphen", "back\\slash", "tab\tchar", "line\nbreak", "'\"$`\\",
}

local function roundtrip(value)
  local command = "LC_ALL=C /bin/sh -c 'printf %s \"$1\"' sh " .. util.shellquote(value)
  local opened, pipe = pcall(io.popen, command, "r")
  local output
  if opened and pipe ~= nil then
    output = pipe:read("*a")
    pipe:close()
  else
    local temporary = os.tmpname()
    os.execute(command .. " > " .. util.shellquote(temporary))
    local handle = assert(io.open(temporary, "rb"))
    output = handle:read("*a")
    handle:close()
    os.remove(temporary)
  end
  assert(output == value, "shellquote round trip changed bytes")
end

return {
  name = "property 11: shell argument round trip is byte-exact",
  run = function(pbt)
    pbt.check("prop11", { any_byte }, 100, function(value) roundtrip(value) end)
    pbt.check("prop11h", { hostile }, 100, function(value) roundtrip(value) end)
    for _, value in ipairs(fixed) do roundtrip(value) end
  end,
}
