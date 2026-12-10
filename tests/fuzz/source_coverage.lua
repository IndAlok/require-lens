-- Run from the checkout. Only the three diagnostic parsers receive corpus bytes.
local function option(index, default, maximum)
  local n = tonumber(arg[index] or default)
  assert(n and n == math.floor(n) and n >= 1 and n <= maximum, "invalid iteration count or seed")
  return n
end
local iterations, seed = option(1, 500, 100000), option(2, 41, 65520)
local state = seed
local function pick(n)
  state = (state * 251 + 1) % 65521
  return state % n + 1
end

local targets, coverage = {}, 0
local function parser(name)
  local path = "src/" .. name .. ".lua"
  targets["@" .. path] = {}
  return dofile(path)
end
local bytecode, source, deps = parser("bytecode"), parser("source"), parser("source_deps")
local version = assert(dofile("src/runtime.lua").detect(_VERSION, rawget(_G, "jit"), math))
if jit then jit.off() end
local dump = string.dump(function() return 1 end, true)
version.bytecode_reference = dump
local corpus = { "", "return 1", "require('a.b')", "local n = require [[mod]]",
  "obj:require(name)", "--[=[comment]=]", "OK\n", "OK-DEPS 1,0,0|2:61\n",
  "SYNTAX 3\n", "UNKNOWN file-changed\n", dump:sub(1, 64), "\27Lua", "\27LJ\2" }
local fragments = { "require", "(", ")", "'", "[=[", "]=]", "--", "\\046", "..",
  "a.b", "\n\r", "\r\n", ":", "|", "0", ",", "\27", "\239\187\191" }
local MAX_BYTES, MAX_SEEDS = 512, 128

local function mutate(input)
  for _ = 1, pick(4) do
    local point, mode = pick(#input + 1), pick(4)
    local fragment = mode == 1 and fragments[pick(#fragments)] or string.char(pick(256) - 1)
    local remove = mode >= 3 and pick(8) or 0
    if mode == 4 then fragment = "" end
    input = (input:sub(1, point - 1) .. fragment .. input:sub(point + remove)):sub(1, MAX_BYTES)
  end
  return input
end

local function exercise(input)
  local scan = assert(deps.scan(input))
  assert(#scan.literal_requires <= deps.MAX_LITERAL_CALLS)
  for _, item in ipairs(scan.literal_requires) do
    assert(#item.module <= deps.MAX_MODULE_BYTES and item.line >= 1 and item.line <= #input + 1)
  end
  local header = bytecode.inspect(input:sub(1, 64), #input, version)
  assert(header.kind == "source" or header.kind == "incompatible"
    or header.kind == "compatible" or header.kind == "unavailable")
  assert(type(source.parse_output(input).kind) == "string")
end

local function trial(input, iteration)
  local previous = {}
  local function record(_, line)
    local path = debug.getinfo(2, "S").source
    local edges = targets[path]
    if not edges then return end
    local from = previous[path] or 0
    previous[path] = line
    edges[from] = edges[from] or {}
    if not edges[from][line] then
      edges[from][line] = true
      coverage = coverage + 1
    end
  end
  local before = coverage
  debug.sethook(record, "l")
  local ok, err = pcall(exercise, input)
  debug.sethook()
  assert(ok, ("seed=%d iteration=%d: %s"):format(seed, iteration, tostring(err)))
  return coverage > before
end

for i, input in ipairs(corpus) do trial(input, -i) end
for i = 1, iterations do
  local input = mutate(corpus[pick(#corpus)])
  if trial(input, i) and #corpus < MAX_SEEDS then corpus[#corpus + 1] = input end
end
assert(coverage > 0, "line hooks did not observe any parser")
print(("seed=%d mutations=%d retained=%d line-transitions=%d")
  :format(seed, iterations, #corpus, coverage))
