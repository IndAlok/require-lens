local elf = require("elf")
local source = require("source")
local source_deps = require("source_deps")

local function result_table(value, label)
  assert(type(value) == "table", label .. " returned a non-table result")
end

local function total(input)
  local header = elf.identify(input)
  result_table(header, "ELF header parser")
  assert(header.kind == "ok" or header.kind == "malformed"
    or header.kind == "not_elf", "ELF header parser returned an unknown kind")

  local symbols = elf.parse_dynsyms({ ok = true, output = input },
    { luaopen_probe = true })
  result_table(symbols, "dynamic symbol parser")
  assert(type(symbols.ok) == "boolean", "dynamic symbol parser omitted status")

  local dynamic = elf.parse_dynamic({ ok = true, output = input })
  result_table(dynamic, "dynamic tag parser")
  assert(type(dynamic.ok) == "boolean", "dynamic tag parser omitted status")
  if dynamic.ok then
    local candidates = elf.embedded_dependency_candidates(dynamic, "/tmp/module.so")
    result_table(candidates, "embedded ELF dependency analysis")
    assert(type(candidates.ok) == "boolean", "dependency analysis omitted status")
    assert(#candidates.dependencies <= 16, "dependency analysis exceeded its node budget")
    local candidate_count = 0
    for _, dependency in ipairs(candidates.dependencies) do
      for _, path in ipairs(dependency.candidate_paths) do
        candidate_count = candidate_count + 1
        assert(path:sub(1, 1) == "/", "relative candidate escaped its context guard")
        assert(#path <= 4096, "candidate path exceeded its byte budget")
      end
    end
    assert(candidate_count <= 16, "dependency analysis exceeded its path budget")
  end

  local compile = source.parse_output(input)
  result_table(compile, "compile-probe response parser")
  assert(type(compile.kind) == "string", "compile-probe parser omitted status")

  local dependencies = source_deps.scan(input)
  assert(dependencies == nil or type(dependencies) == "table",
    "source scanner returned an invalid result")
end

local function fuzz_generator(pbt, corpus)
  local raw = pbt.bytes(2048)
  return {
    pick = function(rng, size)
      local input
      if rng:int(1, 4) == 1 then
        input = corpus[rng:int(1, #corpus)]
      else
        input = raw.pick(rng, size)
      end
      if #input == 0 then return input end
      local edits = rng:int(0, 4)
      for _ = 1, edits do
        local operation = rng:int(1, 3)
        local at = rng:int(1, #input + 1)
        if operation == 1 and #input < 4096 then
          input = input:sub(1, at - 1) .. string.char(rng:int(0, 255))
            .. input:sub(at)
        elseif operation == 2 and #input > 0 then
          input = input:sub(1, at - 1) .. input:sub(math.min(at + 1, #input + 1))
        elseif #input > 0 then
          input = input:sub(1, at - 1) .. string.char(rng:int(0, 255))
            .. input:sub(math.min(at + 1, #input + 1))
        end
      end
      return input
    end,
    shrink = function(value)
      if #value == 0 then return {} end
      return { "", value:sub(1, math.floor(#value / 2)) }
    end,
  }
end

return {
  name = "property 29: bounded parser fuzz smoke",
  run = function(pbt, ctx)
    local corpus = dofile(ctx.repo .. "/tests/fuzz/corpus.lua")
    pbt.check("prop29", { fuzz_generator(pbt, corpus) }, 1200, function(input)
      assert(#input <= 4096, "fuzz input exceeded its byte budget")
      total(input)
    end)
  end,
}
