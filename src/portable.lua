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
