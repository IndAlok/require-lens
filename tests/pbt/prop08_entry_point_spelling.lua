local resolver = require("resolver")

local name_gen = {
  pick = function(rng)
    local chars = "abcXYZ019_-"
    local comps = {}
    for _ = 1, rng:int(1, 3) do
      local part = {}
      for _ = 1, rng:int(1, 5) do
        local at = rng:int(1, #chars)
        part[#part + 1] = chars:sub(at, at)
      end
      comps[#comps + 1] = table.concat(part)
    end
    return table.concat(comps, ".")
  end,
  shrink = function(value) return { (value:gsub("%..*$", "")) } end,
}

local function reference(name, igmark)
  local converted = name:gsub("%.", "_")
  local at = converted:find(igmark, 1, true)
  if at ~= nil then
    return "luaopen_" .. converted:sub(1, at - 1),
      "luaopen_" .. converted:sub(at + #igmark)
  end
  return "luaopen_" .. converted, nil
end

return {
  name = "property 08: entry-point spelling formula and order",
  run = function(pbt)
    pbt.check("prop08", { name_gen }, 100, function(name)
      local primary, fallback = resolver.entry_points(name, "-")
      local expected_primary, expected_fallback = reference(name, "-")
      assert(primary == expected_primary, "primary " .. primary)
      assert(fallback == expected_fallback, "fallback mismatch")
      local no_primary, no_fallback = resolver.entry_points(name, "")
      assert(no_primary == "luaopen_" .. name:gsub("%.", "_"))
      assert(no_fallback == nil)
    end)
  end,
}
