local bytecode = require("bytecode")
local source = require("source")
local scanner = require("source_deps")
local runtime = require("runtime")

return {
  name = "property 31: literal evidence and header boundaries",
  run = function(pbt)
    local separators = { "\n", "\r", "\r\n", "\n\r" }
    pbt.check("prop31-source", {
      pbt.ascii(40, "abABxyzXYZ_019-"), pbt.int(0, 5), pbt.int(1, 4),
    }, 250, function(tail, level, ending)
      local name, nl = "mod." .. "m" .. tail, separators[ending]
      local equals = string.rep("=", level)
      local encoded = name:gsub(".", function(c) return string.format("\\%03d", c:byte()) end)
      local literal = "[" .. equals .. "[" .. nl .. name .. "]" .. equals .. "]"
      local input = "--[=[require 'ignored']=]" .. nl .. "require" .. literal
        .. nl .. "local s = '' .. require('" .. encoded .. "')"
        .. nl .. "obj.require('ignored')"
      local result = assert(scanner.scan(input))
      assert(not result.truncated and result.dynamic_calls == 0 and result.unsupported_literals == 0)
      assert(#result.literal_requires == 2)
      for i, expected_line in ipairs({ 2, 4 }) do
        local item = result.literal_requires[i]
        assert(item.module == name and item.line == expected_line)
      end
    end)

    local profile = assert(runtime.detect(_VERSION, rawget(_G, "jit"), math))
    local dump = string.dump(function() return 42 end, true)
    profile.bytecode_reference = dump
    local header = profile.family == "LuaJIT" and 5 or bytecode.puc_header_size(dump, profile.minor)
    for length = 0, header - 1 do
      local prefix = dump:sub(1, length)
      assert(bytecode.inspect(prefix, #dump, profile).kind == "unavailable")
      if length > 0 then
        assert(bytecode.inspect(prefix, length, profile).kind == "incompatible")
      end
    end
    assert(bytecode.inspect(dump:sub(1, header), header, profile).kind == "incompatible")
    assert(bytecode.inspect(dump:sub(1, 64), #dump, profile).kind == "compatible")
    local comment = "#!" .. string.rep("x", 61) .. "\n"
    assert(bytecode.inspect(comment, #comment, profile).kind == "source")
    assert(bytecode.inspect(comment, #comment + 1, profile).kind == "unavailable")
    assert(bytecode.inspect(comment .. dump, #comment + #dump, profile).kind == "unavailable")

    if profile.family == "LuaJIT" or profile.minor >= 2 then
      assert(bytecode.inspect("\239\187", 3 + #dump, profile).kind == "unavailable")
      local labelled = assert(scanner.scan("::again::require 'after.label'"))
      assert(labelled.literal_requires[1].module == "after.label")
    end
    for _, response in ipairs({ "OK extra", "OK-DEPS", "OK-DEPS 1,0,0|1:2e",
      "LIMIT extra", "SYNTAX not-a-line", "SYNTAX 1e2", "OK-DEPS-ERROR extra" }) do
      assert(source.parse_output(response .. "\n").kind == "unavailable")
    end
  end,
}
