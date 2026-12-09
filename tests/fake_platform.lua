-- Scriptable in-memory platform adapter for unit and property tests.

local M = {}

local Fake = {}
Fake.__index = Fake

local function copy(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for key, item in pairs(value) do out[key] = copy(item) end
  return out
end
M.copy = copy

function M.new(script)
  script = script or {}
  local self = setmetatable({}, Fake)
  self.script = script
  self.calls = {}
  self.opens = {}
  self.headers = script.headers or {}
  self.prefixes = script.prefixes or {}
  self.readelf = script.readelf or {}
  self.dynamic = script.dynamic or {}
  self.identities = script.identities or {}
  self.self_id = script.self_id
  self.self_pid = script.self_pid or "12345"
  self.probed = true
  self.stat_path = "/usr/bin/stat"
  self.readelf_path = "/usr/bin/readelf"
  return self
end

function Fake:probe_tools()
  self.calls[#self.calls + 1] = { method = "probe_tools" }
  return true
end

function Fake:classify(path)
  self.calls[#self.calls + 1] = { method = "classify", path = path }
  local class = self.script.classes and self.script.classes[path]
  if class == nil then
    return { kind = "missing", blocks = false, size = nil }
  end
  return copy(class)
end

function Fake:read_header(path)
  self.calls[#self.calls + 1] = { method = "read_header", path = path }
  local value = self.headers[path]
  if value == nil then
    self.opens[#self.opens + 1] = { path = path, ok = false }
    return nil, "no such fixture header"
  end
  self.opens[#self.opens + 1] = { path = path, ok = true, bytes = #value }
  return value
end

function Fake:read_prefix(path, limit)
  self.calls[#self.calls + 1] = { method = "read_prefix", path = path, limit = limit }
  local value = self.prefixes[path]
  if value == nil then value = self.headers[path] end
  if value == nil then value = "" end
  if value == false then return nil, "fixture prefix failure" end
  if #value > limit then value = value:sub(1, limit) end
  return value
end

function Fake:compile_source(path, expected_size, interpreter, expected_identity,
    include_dependencies)
  self.calls[#self.calls + 1] = { method = "compile_source", path = path,
    expected_size = expected_size, interpreter = interpreter,
    expected_identity = expected_identity,
    include_dependencies = include_dependencies }
  local result = self.script.compiled and self.script.compiled[path]
  if result == nil then return { kind = "ok" } end
  return copy(result)
end

function Fake:read_self_header()
  self.calls[#self.calls + 1] = { method = "read_self_header" }
  local value = self.headers["/proc/self/exe"]
  if value == nil then
    return nil, "no self header fixture"
  end
  return value
end

function Fake:self_pid()
  return self.self_pid
end

function Fake:stat_identity(path)
  self.calls[#self.calls + 1] = { method = "stat_identity", path = path }
  return copy(self.identities[path])
end

function Fake:readelf_dynsyms(path)
  self.calls[#self.calls + 1] = { method = "readelf_dynsyms", path = path }
  local value = self.readelf[path]
  if value == nil then
    return { ok = true, output = "", status = 0, truncated = false }
  end
  return copy(value)
end

function Fake:readelf_dynamic(path)
  self.calls[#self.calls + 1] = { method = "readelf_dynamic", path = path }
  local value = self.dynamic[path]
  if value == nil then
    return { ok = true, output = "There is no dynamic section in this file.\n",
      status = 0, truncated = false }
  end
  return copy(value)
end

return M
