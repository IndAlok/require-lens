local function equal(left, right, seen)
  if left == right then return true end
  if type(left) ~= "table" or type(right) ~= "table" then return false end
  seen = seen or {}
  if seen[left] == right then return true end
  seen[left] = right
  local key, value = next(left)
  while key ~= nil do
    if not equal(value, rawget(right, key), seen) then return false end
    key, value = next(left, key)
  end
  key = next(right)
  while key ~= nil do
    if rawget(left, key) == nil then return false end
    key = next(right, key)
  end
  return true
end

return {
  name = "property 30: bounded JSON codec handles arbitrary bytes and round trips",
  run = function(pbt, ctx)
    local diagnostics = dofile(ctx.repo .. "/src/diagnostics.lua")
    local alphabet = "{}[],:\\\"0123456789.eE+-tfnruals abcdef"
    local function fuzz(input)
      local ok, value, decode_error = pcall(diagnostics.decode_json, input)
      assert(ok, "decoder raised for arbitrary bounded input")
      if value ~= nil then
        local encoded, encode_error = diagnostics.encode_json(value)
        assert(encoded ~= nil, "decoded JSON could not be encoded: " .. tostring(encode_error))
        local roundtrip, roundtrip_error = diagnostics.decode_json(encoded)
        assert(roundtrip_error == nil, "encoded JSON was rejected")
        assert(equal(value, roundtrip), "valid JSON changed after encode/decode")
      else
        assert(type(decode_error) == "string", "invalid input has no controlled error")
      end
    end
    pbt.check("prop30-json-bytes", { pbt.bytes(512) }, 500, fuzz)
    pbt.check("prop30-json-grammar", { pbt.bytes(256, alphabet) }, 500, fuzz)

    pbt.check("prop30-json-string-roundtrip", {
      pbt.ascii(128, "abcXYZ09 []{}\\\"")
    }, 200, function(value)
      local array = diagnostics.array({ value, diagnostics.null, false })
      local object = { array = array, empty_array = diagnostics.array(), empty_object = {} }
      local encoded = assert(diagnostics.encode_json(object))
      local decoded = assert(diagnostics.decode_json(encoded))
      assert(equal(object, decoded), "structured JSON value changed after round trip")
      assert(encoded:find('"empty_array":[]', 1, true) ~= nil)
      assert(encoded:find('"empty_object":{}', 1, true) ~= nil)
    end)
  end,
}
