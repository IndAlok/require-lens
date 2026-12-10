-- The Python launcher owns filesystem inspection on platforms without GNU
-- stat and /proc. Only hex-encoded paths cross this private protocol.
local M = {}
local util = require("util")
local source = require("source")

local function request(operation, path, extra)
  local encoded = path:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end)
  io.stdout:write("RL ", operation, " ", encoded)
  if extra ~= nil then io.stdout:write(" ", tostring(extra)) end
  io.stdout:write("\n")
  io.stdout:flush()
  local response = assert(io.stdin:read("*l"), "portable launcher disconnected")
  local kind, detail = response:match("^([%w%-]+)%s?(.*)$")
  assert(kind, "malformed portable launcher response")
  return kind, detail
end

local function readelf(operation, path)
  local status, data = request(operation, path)
  local bytes = status == "bytes" and #data <= 131072 and util.unhex(data)
  return { ok = not not bytes, output = bytes or "", status = bytes and 0 or 1 }
end

function M.new()
  return {
    classify = function(_, path)
      local kind, detail = request("stat", path)
      if kind == "regular" then
        local size, identity = detail:match("^(%d+)|([-0-9:]+)$")
        if size == nil then
          return { kind = "uninspected", blocks = true,
            limit = "Portable regular-file identity response was malformed." }
        end
        return { kind = kind, readable = true, size = tonumber(size), identity = identity }
      end
      if kind == "dir" then
        return { kind = kind, readable = true, size = tonumber(detail) }
      end
      if kind == "missing" then return { kind = kind } end
      return {
        kind = "uninspected", blocks = true,
        limit = "Candidate '" .. path .. "': " .. detail,
      }
    end,
    loader_cache = function(_, path)
      local kind, detail = request("ld-cache", path)
      return kind == "bytes" and #detail <= 524288 and util.unhex(detail) or nil
    end,
    cwd = function(_, path)
      local kind, detail = request("cwd", path)
      return kind == "directory" and util.unhex(detail) or nil
    end,
    read_header = function(_, path)
      local kind, detail = request("prefix", path)
      return kind == "prefix" and util.unhex(detail) or nil
    end,
    readelf_dynsyms = function(_, path) return readelf("elf-symbols", path) end,
    readelf_dynamic = function(_, path) return readelf("elf-dynamic", path) end,
    foreign_dependencies = function(_, path)
      local kind, detail = request("native-deps", path)
      if kind ~= "deps" then return nil end
      local format, encoded = detail:match("^([^|]+)|(.*)$")
      if format ~= "PE" and format ~= "Mach-O" then return nil end
      local result = { format = format, dependencies = {} }
      for item in encoded:gmatch("[^,]+") do
        local typ, hex = item:match("^([a-z_]+):(%x+)$")
        local name = hex and util.unhex(hex)
        if not name then return nil end
        if typ == "install_name" then result.install_name = name
        elseif typ == "export_limit" then result.export_limit = true
        elseif typ == "forward" then
          local symbol, target = name:match("^([^%z]+)%z([^%z]+)$")
          if not target then return nil end
          result.forwarders = result.forwarders or {}
          result.forwarders[#result.forwarders + 1] = { symbol = symbol, target = target }
        elseif typ == "build" then
          local platform, minimum, sdk = name:match("^(%d+):(%d+%.%d+%.%d+):(%d+%.%d+%.%d+)$")
          if not sdk then return nil end
          result.targets = result.targets or {}
          result.targets[#result.targets + 1] = { platform = platform, minimum = minimum, sdk = sdk }
        else result.dependencies[#result.dependencies + 1] = { kind = typ, name = name } end
      end
      return result
    end,
    native_identity = function(_, path)
      return request("native", path)
    end,
    read_prefix = function(_, path, limit)
      if limit ~= 64 then
        return nil, "portable prefix reader supports the fixed 64-byte diagnostic budget"
      end
      local kind, detail = request("prefix", path)
      if kind ~= "prefix" then return nil, detail end
      local bytes = util.unhex(detail)
      if bytes == nil or #bytes > limit then
        return nil, "portable prefix response was malformed or exceeded its budget"
      end
      return bytes
    end,
    compile_source = function(_, path, expected_size, _, expected_identity,
        include_dependencies)
      if type(expected_size) ~= "number" or expected_size < 0
        or expected_size ~= math.floor(expected_size) then
        return { kind = "unavailable", reason = "source size was unavailable" }
      end
      if expected_size > source.MAX_BYTES then return { kind = "too_large" } end
      if type(expected_identity) ~= "string" or expected_identity == "" then
        return { kind = "unavailable", reason = "candidate file identity is unavailable" }
      end
      local request_data = string.format("%.0f", expected_size) .. "|" .. expected_identity
        .. "|" .. (include_dependencies and "1" or "0")
      local status, detail = request("compile", path, request_data)
      return source.from_status(status, detail)
    end,
  }
end

return M
