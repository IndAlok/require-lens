local resolver = require("resolver")
local fake = require("fake_platform")

local pool = {
  "alpha/?.lua", "./rel/?.lua", "dup/?.lua", "no_marker.lua", "two/?/?.lua",
  "100%/?.lua", "", "trail/?.lua",
}

local list_gen = {
  pick = function(rng)
    local out = {}
    for _ = 1, rng:int(1, 12) do out[#out + 1] = rng:pick(pool) end
    return out
  end,
  shrink = function(value)
    local out = {}
    for i = 1, math.floor(#value / 2) do out[i] = value[i] end
    return { out }
  end,
}

local function ref_substitute(template, replacement)
  local out, start = {}, 1
  while true do
    local at = template:find("?", start, true)
    if at == nil then out[#out + 1] = template:sub(start); break end
    out[#out + 1] = template:sub(start, at - 1)
    out[#out + 1] = replacement
    start = at + 1
  end
  return table.concat(out)
end

return {
  name = "property 04: candidate order and empty-template handling",
  run = function(pbt)
    pbt.check("prop04", { list_gen }, 100, function(list)
      local ctx = {
        name = "x", name_path = "x", root_name = "x", is_dotted = false,
        version = "Lua 5.4", path = table.concat(list, ";"), cpath = "",
        config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
        loaded = {}, preload = {}, searchers_ok = true,
      }
      local adapter = fake.new({})
      local resolution = resolver.resolve(ctx, adapter)
      local index = 0
      for _, candidate in ipairs(resolution.candidates) do
        if candidate.stage == "lua" then
          index = index + 1
          assert(candidate.path == ref_substitute(list[index], "x"),
            "candidate path differs from literal substitution")
        end
      end
      assert(index == #list, "candidate count " .. index .. " ~= " .. #list
        .. " path=" .. string.format("%q", ctx.path))
      for _, call in ipairs(adapter.calls) do
        if call.method == "classify" then
          assert(call.path ~= "", "an empty template reached the adapter")
        end
      end
    end)
  end,
}
