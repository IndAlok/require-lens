local resolver = require("resolver")
local rules = require("rules")
local fake = require("fake_platform")

local states = { "missing", "unreadable", "uninspected", "readable", "readable" }
local sequence_gen = {
  pick = function(rng)
    local out = {}
    for _ = 1, rng:int(1, 10) do out[#out + 1] = rng:pick(states) end
    return out
  end,
  shrink = function() return {} end,
}

local function class_for(state)
  if state == "readable" then
    return { kind = "regular", readable = true, blocks = false, size = 1 }
  elseif state == "unreadable" or state == "uninspected" then
    return { kind = state, blocks = true, limit = state .. " limit" }
  end
  return { kind = "missing", blocks = false }
end

return {
  name = "property 07: SHADOWED finding lists exactly the shadowed paths",
  run = function(pbt)
    pbt.check("prop07", { sequence_gen }, 200, function(sequence)
      local paths, classes = {}, {}
      for i, state in ipairs(sequence) do
        paths[i] = "shadow/" .. i .. ".lua"
        classes[paths[i]] = class_for(state)
      end
      local ctx = {
        name = "x", name_path = "x", root_name = "x", is_dotted = false,
        version = "Lua 5.4", path = table.concat(paths, ";"), cpath = "",
        config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
        loaded = {}, preload = {}, searchers_ok = true,
      }
      local resolution = resolver.resolve(ctx, fake.new({ classes = classes }))
      local expected = {}
      for _, candidate in ipairs(resolution.candidates) do
        if candidate.state == "shadowed" then expected[#expected + 1] = candidate.path end
      end
      local report = rules.diagnose(ctx, resolution, fake.new({}), {})
      local shadow = nil
      for _, finding in ipairs(report.findings) do
        if finding.code == "SHADOWED" then shadow = finding end
      end
      if #expected == 0 then
        assert(shadow == nil, "unexpected SHADOWED finding")
      else
        assert(shadow ~= nil, "missing SHADOWED finding")
        assert(shadow.evidence == "Later readable candidates are shadowed in search order: "
          .. table.concat(expected, ", ") .. ".", "shadow list mismatch")
      end
    end)
  end,
}
