local resolver = require("resolver")

local function ref_substitute(template, mark, replacement)
  if mark == "" then return template end
  local out, start = {}, 1
  while true do
    local at = template:find(mark, start, true)
    if at == nil then out[#out + 1] = template:sub(start); break end
    out[#out + 1] = template:sub(start, at - 1)
    out[#out + 1] = replacement
    start = at + #mark
  end
  return table.concat(out)
end

local function ref_to_path(name, dirsep)
  local out = {}
  for i = 1, #name do
    local c = name:sub(i, i)
    out[#out + 1] = c == "." and dirsep or c
  end
  return table.concat(out)
end

local name_gen = {
  pick = function(rng)
    local chars = "abcXYZ019_-"
    local comps = {}
    for _ = 1, rng:int(1, 4) do
      local part = {}
      for _ = 1, rng:int(1, 6) do
        local at = rng:int(1, #chars)
        part[#part + 1] = chars:sub(at, at)
      end
      comps[#comps + 1] = table.concat(part)
    end
    return table.concat(comps, ".")
  end,
  shrink = function(value) return { (value:gsub("%..*$", "")) } end,
}

local template_gen = {
  pick = function(rng)
    local chars = "?%/.-abc_"
    local out = {}
    for _ = 1, rng:int(0, 14) do
      local at = rng:int(1, #chars)
      out[#out + 1] = chars:sub(at, at)
    end
    return table.concat(out)
  end,
  shrink = function(value) return { value:sub(1, math.floor(#value / 2)) } end,
}

return {
  name = "property 03: literal path and marker substitution",
  run = function(pbt)
    pbt.check("prop03", { name_gen, template_gen }, 150, function(name, template)
      local expected_path = ref_to_path(name, "/")
      assert(resolver.to_path(name, "/") == expected_path)
      assert(resolver.substitute(template, "?", expected_path)
        == ref_substitute(template, "?", expected_path))
    end)
  end,
}
