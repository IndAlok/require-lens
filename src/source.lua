-- Shared result model for bounded, compile-only source diagnostics.

local M = {}
M.MAX_BYTES = 1024 * 1024
M.TIMEOUT_SECONDS = 5
M.MAX_RESULT_BYTES = 16384
M.MAX_LITERAL_CALLS = 16

local function valid_module_name(name)
  if type(name) ~= "string" or #name == 0 or #name > 255
    or name:sub(1, 1) == "." or name:sub(-1) == "."
    or name:find("..", 1, true) ~= nil then
    return false
  end
  local component_start = true
  for index = 1, #name do
    local byte = name:byte(index)
    if byte == 46 then
      if component_start then return false end
      component_start = true
    elseif (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)
      or (byte >= 48 and byte <= 57) or byte == 95 or byte == 45 then
      component_start = false
    else
      return false
    end
  end
  return not component_start
end

local function dependency_analysis(detail)
  local metadata, encoded_items = detail:match("^([0-9]+,[0-9]+,[01])|(.*)$")
  if metadata == nil then return nil end
  local dynamic, unsupported, truncated = metadata:match("^(%d+),(%d+),([01])$")
  dynamic, unsupported = tonumber(dynamic), tonumber(unsupported)
  if dynamic == nil or unsupported == nil or dynamic > 100000
    or unsupported > 100000 then
    return nil
  end

  local dependencies = {}
  if encoded_items ~= "" then
    for item in (encoded_items .. ","):gmatch("(.-),") do
      local line_text, hex = item:match("^([1-9][0-9]*):([0-9a-f]+)$")
      local line = line_text and tonumber(line_text) or nil
      if line == nil or line > M.MAX_BYTES + 1 or #hex > 510 or #hex % 2 ~= 0
        or #dependencies >= M.MAX_LITERAL_CALLS then
        return nil
      end
      local bytes = {}
      for index = 1, #hex, 2 do
        local byte = tonumber(hex:sub(index, index + 1), 16)
        if byte == nil or byte > 127 then return nil end
        bytes[#bytes + 1] = string.char(byte)
      end
      local name = table.concat(bytes)
      if not valid_module_name(name) then return nil end
      dependencies[#dependencies + 1] = { module = name, line = line }
    end
  end

  return {
    status = "partial",
    method = "bounded-lexical-scan",
    complete = false,
    literal_requires = dependencies,
    dynamic_calls = dynamic,
    unsupported_literals = unsupported,
    truncated = truncated == "1",
  }
end

function M.from_status(status, detail)
  if detail ~= nil and (type(detail) ~= "string" or #detail > M.MAX_RESULT_BYTES) then
    return { kind = "unavailable", reason = "invalid compiler response" }
  end
  local empty = detail == nil or detail == ""
  if status == "OK-DEPS" or status == "deps" then
    local analysis = dependency_analysis(detail or "")
    if analysis == nil then
      return { kind = "unavailable", reason = "invalid dependency-scan response" }
    end
    return { kind = "ok", analysis = analysis }
  end
  if (status == "OK-DEPS-ERROR" or status == "deps-error") and empty then
    return { kind = "ok", analysis = { status = "unavailable",
      reason = "the packaged dependency scanner could not run" } }
  end

  if (status == "OK" or status == "ok") and empty then
    return { kind = "ok" }
  end
  if status == "SYNTAX" or status == "syntax" then
    if empty then return { kind = "syntax_error" } end
    if #detail <= 9 and detail:match("^[1-9][0-9]*$") then
      return { kind = "syntax_error", line = tonumber(detail) }
    end
    return { kind = "unavailable", reason = "invalid compiler response" }
  end
  if (status == "LIMIT" or status == "limit") and empty then
    return { kind = "too_large" }
  end
  if status == "UNKNOWN" or status == "unknown" then
    return { kind = "unavailable", reason = detail or "source inspection was inconclusive" }
  end
  if (status == "CHANGED" or status == "changed") and empty then
    return { kind = "changed" }
  end
  return { kind = "unavailable", reason = "source compiler returned an invalid result" }
end

function M.parse_output(output)
  if type(output) ~= "string" or #output > M.MAX_RESULT_BYTES then
    return M.from_status("UNKNOWN", "invalid-output")
  end
  local status, detail = output:match("^([A-Z%-]+) ([%w,|:%-]+)\n$")
  if status == nil then status = output:match("^([A-Z%-]+)\n$") end
  if status == nil then return M.from_status("UNKNOWN", "invalid-output") end
  if status == "UNKNOWN" and detail == "file-changed" then
    return M.from_status("CHANGED")
  end
  return M.from_status(status, detail)
end

return M
