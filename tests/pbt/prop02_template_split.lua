local resolver = require("resolver")

local function ref_53(path, sep)
  local out = {}
  if path == "" then return out end
  local i, n = 1, #path
  while i <= n do
    while i <= n and path:sub(i, i) == sep do i = i + 1 end
    if i > n then break end
    local start = i
    while i <= n and path:sub(i, i) ~= sep do i = i + 1 end
    out[#out + 1] = path:sub(start, i - 1)
  end
  return out
end

local function ref_54(path, sep)
  local out = {}
  if path == "" then out[1] = ""; return out end
  local start = 1
  while true do
    local at = path:find(sep, start, true)
    if at == nil then out[#out + 1] = path:sub(start); break end
    out[#out + 1] = path:sub(start, at - 1)
    start = at + #sep
  end
  return out
end

local function assert_same(actual, expected)
  assert(#actual == #expected, "length " .. #actual .. " ~= " .. #expected)
  for i = 1, #expected do assert(actual[i] == expected[i], "entry " .. i) end
end

return {
  name = "property 02: version-exact template splitting",
  run = function(pbt)
    pbt.check("prop02", { pbt.bytes(40, ";ab/.") }, 150, function(path)
      assert_same(resolver.split_templates("Lua 5.3", path, ";"), ref_53(path, ";"))
      assert_same(resolver.split_templates("Lua 5.4", path, ";"), ref_54(path, ";"))
      assert_same(resolver.split_templates("Lua 5.5", path, ";"), ref_54(path, ";"))
    end)
  end,
}
