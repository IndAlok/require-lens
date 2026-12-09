-- Compile source bytes from stdin. This helper never invokes the compiled chunk.
local MAX_BYTES = 1024 * 1024

local function finish(status, detail)
  io.stdout:write(status)
  if detail ~= nil and detail ~= "" then io.stdout:write(" ", detail) end
  io.stdout:write("\n")
  io.stdout:flush()
  os.exit(0)
end

local function encode_dependency_analysis(source_text)
  local script_path = type(arg) == "table" and arg[0] or nil
  if type(script_path) ~= "string" or script_path == "" then return nil end
  local separator = 0
  for index = 1, #script_path do
    local byte = script_path:byte(index)
    if byte == 47 or byte == 92 then separator = index end
  end
  local module_path = script_path:sub(1, separator) .. "source-deps.lua"
  local loader = loadfile(module_path)
  if type(loader) ~= "function" then return nil end
  local loaded, analyzer = pcall(loader)
  if not loaded or type(analyzer) ~= "table"
    or type(analyzer.scan) ~= "function" then
    return nil
  end
  local scanned, result = pcall(analyzer.scan, source_text)
  if not scanned or type(result) ~= "table" then return nil end

  local items = {}
  for _, item in ipairs(result.literal_requires or {}) do
    local bytes = {}
    for index = 1, #item.module do
      bytes[index] = string.format("%02x", item.module:byte(index))
    end
    items[#items + 1] = string.format("%.0f:%s", item.line, table.concat(bytes))
  end
  return table.concat({
    tostring(result.dynamic_calls or 0),
    tostring(result.unsupported_literals or 0),
    result.truncated and "1" or "0",
  }, ",") .. "|" .. table.concat(items, ",")
end

local expected = tonumber(os.getenv("REQUIRE_LENS_SOURCE_SIZE"))
if expected == nil or expected < 0 or expected ~= math.floor(expected) then
  finish("UNKNOWN", "invalid-size")
end
if expected > MAX_BYTES then finish("LIMIT") end

local source_file = type(arg) == "table" and arg[1] or nil
local source
if type(source_file) == "string" and source_file ~= "" then
  local input = io.open(source_file, "rb")
  if input == nil then finish("UNKNOWN", "source-file-unavailable") end
  source = input:read(MAX_BYTES + 1)
  local closed = input:close()
  if closed == nil then finish("UNKNOWN", "source-file-unavailable") end
else
  source = io.stdin:read(MAX_BYTES + 1)
end
if source == nil then source = "" end
if #source > MAX_BYTES then finish("LIMIT") end
if #source ~= expected then finish("UNKNOWN", "file-changed") end

local global_table = type(_G) == "table" and _G or {}
local is_luajit = type(rawget(global_table, "jit")) == "table"
local puc_51 = _VERSION == "Lua 5.1" and not is_luajit
if not puc_51 and source:sub(1, 3) == "\239\187\191" then
  source = source:sub(4)
end
if source:sub(1, 1) == "#" then
  local newline = source:find("\n", 1, true)
  if newline == nil then
    source = ""
  else
    source = "\n" .. source:sub(newline + 1)
  end
end

-- A path may have changed after its initial header check. Never send a binary
-- chunk to the compiler, even in a source-only mode.
if source:byte(1) == 0x1b then finish("UNKNOWN", "binary-input") end

local compile_ok, chunk, err = pcall(function()
  if puc_51 or is_luajit then
    return loadstring(source, "@require-lens-source")
  end
  return load(source, "@require-lens-source", "t")
end)
if not compile_ok then finish("UNKNOWN", "compiler-error") end
if chunk ~= nil then
  if os.getenv("REQUIRE_LENS_SOURCE_DEPENDENCIES") == "1" then
    local encoded = encode_dependency_analysis(source)
    if encoded == nil then finish("OK-DEPS-ERROR") end
    finish("OK-DEPS", encoded)
  end
  finish("OK")
end

local line = type(err) == "string" and err:match(":(%d+):") or nil
if line ~= nil and #line <= 9 then
  finish("SYNTAX", line)
end
finish("SYNTAX")
