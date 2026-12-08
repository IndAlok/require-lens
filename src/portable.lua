-- The Python launcher owns filesystem inspection on platforms without GNU
-- stat and /proc. Only hex-encoded paths cross this private protocol.
local M = {}

local function request(operation, path)
  local encoded = path:gsub(".", function(byte)
    return string.format("%02x", byte:byte())
  end)
  io.stdout:write("RL ", operation, " ", encoded, "\n")
  io.stdout:flush()
  local response = assert(io.stdin:read("*l"), "portable launcher disconnected")
  local kind, detail = response:match("^(%w+)%s?(.*)$")
  assert(kind, "malformed portable launcher response")
  return kind, detail
end

function M.new()
  return {
    classify = function(_, path)
      local kind, detail = request("stat", path)
      if kind == "regular" or kind == "dir" then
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
  }
end

return M
