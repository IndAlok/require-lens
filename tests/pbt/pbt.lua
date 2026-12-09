-- Small dependency-free property-testing harness. A generator is a table
-- with pick(rng, size) and shrink(value). Properties run with a fixed seed
-- derived from the property name, so failures are reproducible.

local M = {}
local unpack_values = table.unpack or unpack

local function seed_from(text)
  local seed = 1471
  for i = 1, #text do
    seed = (seed * 131 + text:byte(i)) % 2147483647
  end
  return seed
end

local RNG = {}
RNG.__index = RNG

function RNG:next()
  -- Numerical Recipes LCG, kept within exact Lua integer range.
  self.state = (self.state * 1664525 + 1013904223) % 4294967296
  return self.state
end

function RNG:int(low, high)
  if high <= low then return low end
  return low + (self:next() % (high - low + 1))
end

function RNG:pick(list)
  return list[self:int(1, #list)]
end

local function new_rng(seed)
  local state = seed % 4294967296
  if state == 0 then state = 1 end
  return setmetatable({ state = state }, RNG)
end
M.new_rng = new_rng
M.seed_from = seed_from

function M.gen(pick, shrink)
  return { pick = pick, shrink = shrink }
end

function M.int(low, high)
  return M.gen(function(rng)
    return rng:int(low, high)
  end, function(value)
    local out = {}
    if value ~= low then
      out[#out + 1] = low
      local mid = math.floor((value + low) / 2)
      if mid ~= value and mid ~= low then out[#out + 1] = mid end
    end
    return out
  end)
end

function M.bool()
  return M.gen(function(rng)
    return rng:int(0, 1) == 1
  end, function(value)
    if value then return { false } end
    return {}
  end)
end

function M.oneof(list)
  return M.gen(function(rng)
    return rng:pick(list)
  end, function(value)
    if value ~= list[1] then return { list[1] } end
    return {}
  end)
end

function M.bytes(max_length, alphabet)
  alphabet = alphabet or ""
  return M.gen(function(rng)
    local length = rng:int(0, max_length)
    local out = {}
    for i = 1, length do
      if alphabet == "" then
        out[i] = string.char(rng:int(0, 255))
      else
        local at = rng:int(1, #alphabet)
        out[i] = alphabet:sub(at, at)
      end
    end
    return table.concat(out)
  end, function(value)
    local out = {}
    if #value > 0 then
      out[#out + 1] = ""
      out[#out + 1] = value:sub(1, math.floor(#value / 2))
      out[#out + 1] = value:sub(1, #value - 1)
    end
    return out
  end)
end

function M.ascii(max_length, alphabet)
  return M.bytes(max_length, alphabet)
end

local function pack(...)
  return { n = select("#", ...), ... }
end

function M.check(name, generators, iterations, check_fn)
  local rng = new_rng(seed_from(name))
  local function run(values)
    return pcall(check_fn, unpack_values(values, 1, values.n))
  end
  local function fail(values, err)
    local rendered = {}
    for i = 1, values.n do
      rendered[#rendered + 1] = string.format("%q", tostring(values[i]))
    end
    error(name .. " failed with [" .. table.concat(rendered, ", ") .. "]: " .. tostring(err), 0)
  end
  for iteration = 1, iterations do
    local size = math.floor((iteration - 1) * 100 / iterations)
    local values = { n = #generators }
    for i, generator in ipairs(generators) do
      values[i] = generator.pick(rng, size)
    end
    local ok, err = run(values)
    if not ok then
      -- Shrink each generator in turn while the failure survives.
      local changed = true
      local rounds = 0
      while changed and rounds < 100 do
        changed = false
        rounds = rounds + 1
        for i, generator in ipairs(generators) do
          local candidates = generator.shrink and generator.shrink(values[i]) or {}
          for _, candidate in ipairs(candidates) do
            local trial = { n = values.n, unpack_values(values, 1, values.n) }
            trial[i] = candidate
            local shrink_ok = run(trial)
            if not shrink_ok then
              values = trial
              changed = true
              break
            end
          end
          if changed then break end
        end
      end
      fail(values, err)
    end
  end
  return true
end

return M
