local resolver = require("resolver")
local fake = require("fake_platform")

local states = { "missing", "unreadable", "uninspected", "readable", "readable", "readable" }

local sequence_gen = {
  pick = function(rng)
    local out = {}
    for _ = 1, rng:int(1, 12) do out[#out + 1] = rng:pick(states) end
    return out
  end,
  shrink = function(value)
    local out = {}
    for i = 1, math.floor(#value / 2) do out[i] = value[i] end
    return { out }
  end,
}

local function class_for(state)
  if state == "readable" then
    return { kind = "regular", readable = true, blocks = false, size = 1 }
  elseif state == "unreadable" then
    return { kind = "unreadable", blocks = true, limit = "permission denied for " .. state }
  elseif state == "uninspected" then
    return { kind = "uninspected", blocks = true, limit = "special file" }
  end
  return { kind = "missing", blocks = false }
end

local function reference(sequence)
  local result = {}
  local winner, blocked = nil, false
  for i, state in ipairs(sequence) do
    if state == "readable" then
      if winner ~= nil then
        result[i] = result[winner] == "provisional" and "possible" or "shadowed"
      elseif blocked then
        result[i] = "provisional"
        winner = i
      else
        result[i] = "selected"
        winner = i
      end
    else
      result[i] = state
      if winner == nil and (state == "unreadable" or state == "uninspected") then
        blocked = true
      end
    end
  end
  return result, winner
end

local function resolve_sequence(sequence)
  local paths, classes = {}, {}
  for i, state in ipairs(sequence) do
    paths[i] = "fixture/" .. i .. "/x.lua"
    classes[paths[i]] = class_for(state)
  end
  local ctx = {
    name = "x", name_path = "x", root_name = "x", is_dotted = false,
    version = "Lua 5.4", path = table.concat(paths, ";"), cpath = "",
    config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
    loaded = {}, preload = {}, searchers_ok = true,
  }
  local resolution = resolver.resolve(ctx, fake.new({ classes = classes }))
  return resolution, paths
end

return {
  name = "property 06: selection, provisional and shadow rule",
  run = function(pbt)
    pbt.check("prop06", { sequence_gen }, 200, function(sequence)
      local expected, winner = reference(sequence)
      local resolution, paths = resolve_sequence(sequence)
      local index = 0
      for _, candidate in ipairs(resolution.candidates) do
        if candidate.stage == "lua" then
          index = index + 1
          assert(candidate.state == expected[index],
            "candidate " .. index .. " state " .. candidate.state .. " ~= "
              .. tostring(expected[index]))
        end
      end
      assert(index == #sequence, "candidate count differs from the sequence")
      if winner == nil then
        assert(resolution.selected_kind == nil)
      elseif expected[winner] == "selected" then
        assert(resolution.selected_kind == "selected")
        assert(resolution.selected.path == paths[winner])
      else
        assert(resolution.selected_kind == "provisional")
        assert(resolution.selected == nil)
        assert(resolution.winner.path == paths[winner])
      end
    end)
  end,
}
