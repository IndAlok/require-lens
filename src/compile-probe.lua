-- Compile bounded source bytes from stdin or a private file. Never run the chunk.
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

local source_file = os.getenv("REQUIRE_LENS_SOURCE_FILE")
local source, read_error
if type(source_file) == "string" and source_file ~= "" then
  local input = io.open(source_file, "rb")
  if input == nil then finish("UNKNOWN", "source-file-unavailable") end
  source, read_error = input:read(MAX_BYTES + 1)
  local closed = input:close()
  if closed == nil then finish("UNKNOWN", "source-file-unavailable") end
else
  source, read_error = io.stdin:read(MAX_BYTES + 1)
end
if read_error then finish("UNKNOWN", "source-read-error") end
if source == nil then source = "" end
if #source > MAX_BYTES then finish("LIMIT") end
if #source ~= expected then finish("UNKNOWN", "file-changed") end

local global_table = type(_G) == "table" and _G or {}
local is_luajit = type(rawget(global_table, "jit")) == "table"
local puc_51 = _VERSION == "Lua 5.1" and not is_luajit
local text = source
if not puc_51 and text:sub(1, 3) == "\239\187\191" then text = text:sub(4) end
local shebang = is_luajit and text:sub(1, 2) == "#!" or not is_luajit and text:sub(1, 1) == "#"
local payload = 1
if shebang then
  local newline = text:find(is_luajit and "[\r\n]" or "\n")
  payload = newline and newline + 1 or #text + 1
  if is_luajit and newline then
    local a, b = text:byte(newline, newline + 1)
    if a ~= b and (b == 10 or b == 13) then payload = payload + 1 end
  end
end
if text:byte(payload) == 27 then finish("UNKNOWN", "binary-input") end
if shebang then text = "\n" .. text:sub(payload) end

local compile_ok, chunk, err = pcall(function()
  if puc_51 then
    return loadstring(text, "@require-lens-source")
  end
  return load(is_luajit and source or text, "@require-lens-source", "t")
end)
if not compile_ok then finish("UNKNOWN", "compiler-error") end
if chunk ~= nil then
  if os.getenv("REQUIRE_LENS_SOURCE_DEPENDENCIES") == "1" then
    local encoded = encode_dependency_analysis(text)
    if encoded == nil then finish("OK-DEPS-ERROR") end
    finish("OK-DEPS", encoded)
  end
  finish("OK")
end

if type(err) ~= "string" or err == "not enough memory" then finish("UNKNOWN", "compiler-error") end
local line = err:match("^require%-lens%-source:(%d+):")
if line ~= nil and #line <= 9 then
  finish("SYNTAX", line)
end
finish("SYNTAX")
