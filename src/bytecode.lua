-- Bounded bytecode-header compatibility checks. This module never loads a
-- candidate chunk; matching headers do not establish that its body is valid.

local M = {}
M.PREFIX_BYTES = 64

local function puc_header_size(reference, minor)
  if minor == 1 then return 12 end
  if minor == 2 then return 18 end
  if type(reference) ~= "string" then return nil end
  if minor == 3 then
    local integer_size, number_size = reference:byte(16), reference:byte(17)
    if integer_size == nil or number_size == nil then return nil end
    return 17 + integer_size + number_size
  end
  if minor == 4 then
    local integer_size, number_size = reference:byte(14), reference:byte(15)
    if integer_size == nil or number_size == nil then return nil end
    return 15 + integer_size + number_size
  end
  if minor == 5 then
    local position = 13
    for _ = 1, 4 do
      local size = reference:byte(position)
      if size == nil or size > 16 then return nil end
      position = position + 1 + size
      if position > #reference + 1 then return nil end
    end
    return position - 1
  end
  return nil
end
M.puc_header_size = puc_header_size

local function uleb(bytes, position)
  local value, multiplier = 0.0, 1.0
  for _ = 1, 5 do
    local byte = bytes:byte(position)
    if byte == nil then return nil, "incomplete" end
    if multiplier == 268435456 and byte > 15 then return nil, "overflow" end
    value = value + (byte % 128) * multiplier
    if byte < 128 then
      return value, position + 1
    end
    multiplier = multiplier * 128
  end
  return nil, "overlong"
end

local function has_flag(flags, flag)
  return math.floor(flags / flag) % 2 == 1
end

local function result(kind, message)
  return { kind = kind, message = message }
end

local function incomplete(file_size, bytes, required, description)
  if type(file_size) == "number" and file_size < required then
    return result("incompatible", "The selected Lua file begins with bytecode magic, but its "
      .. description .. " is truncated; the target loader will reject it.")
  end
  return result("unavailable", "The bytecode " .. description
    .. " could not be read completely within the bounded prefix; compatibility is unknown.")
end

local function inspect_puc(bytes, file_size, runtime)
  if #bytes < 4 and ("\27Lua"):sub(1, #bytes) == bytes then
    return incomplete(file_size, bytes, 4, "PUC Lua signature")
  end
  if bytes:sub(1, 4) ~= "\27Lua" then
    return result("incompatible", "The selected Lua file starts with a binary-chunk marker, "
      .. "but it is not a PUC Lua chunk; the target loader will reject it.")
  end

  local minor = runtime.minor
  local version = "Lua 5." .. minor
  local expected_version = string.char(0x50 + minor)
  if #bytes < 5 then
    return incomplete(file_size, bytes, 5, "PUC Lua header")
  end
  if bytes:sub(5, 5) ~= expected_version then
    local found = bytes:byte(5)
    return result("incompatible", "The selected Lua file has PUC Lua bytecode version byte "
      .. string.format("0x%02x", found) .. ", while this interpreter expects "
      .. version .. "; the target loader will reject it.")
  end

  local reference = runtime.bytecode_reference
  local header_size = puc_header_size(reference, minor)
  if header_size == nil then
    return result("unavailable", "The PUC Lua bytecode version is not covered by the "
      .. "verified header model.")
  end
  if #bytes < header_size then
    return incomplete(file_size, bytes, header_size, "PUC Lua header")
  end

  if type(reference) ~= "string" or #reference < header_size then
    return result("unavailable", "This interpreter did not provide a complete reference "
      .. "bytecode header; compatibility is unknown.")
  end
  if bytes:sub(1, header_size) ~= reference:sub(1, header_size) then
    return result("incompatible", "The selected Lua file has a PUC Lua " .. version
      .. " version marker, but its bytecode header differs from this interpreter's "
      .. "integer, instruction, number or representation header; the target loader "
      .. "will reject it.")
  end
  if file_size == header_size then return incomplete(file_size, bytes, header_size + 1, "chunk") end
  return result("compatible", "The selected Lua file's PUC Lua " .. version
    .. " bytecode header matches this interpreter. The remaining chunk was not validated.")
end

local function inspect_luajit(bytes, file_size, runtime)
  if #bytes < 3 and ("\27LJ"):sub(1, #bytes) == bytes then
    return incomplete(file_size, bytes, 3, "LuaJIT signature")
  end
  if bytes:sub(1, 3) ~= "\27LJ" then
    return result("incompatible", "The selected Lua file starts with a binary-chunk marker, "
      .. "but it is not LuaJIT bytecode; the LuaJIT loader will reject it.")
  end
  if #bytes < 4 then return incomplete(file_size, bytes, 4, "LuaJIT header") end
  if bytes:byte(4) ~= 2 then
    return result("incompatible", "The selected Lua file uses LuaJIT bytecode format "
      .. tostring(bytes:byte(4)) .. "; this LuaJIT 2.1 runtime expects format 2, so its "
      .. "loader will reject the file.")
  end

  local flags, next_position = uleb(bytes, 5)
  if flags == nil then
    if next_position == "overflow" or next_position == "overlong" then
      return result("unavailable", "The selected LuaJIT flags integer exceeds the "
        .. "diagnostic parser's 32-bit encoding budget; compatibility is unknown.")
    end
    return incomplete(file_size, bytes, #bytes + 1, "LuaJIT flags field")
  end
  if flags > 31 then
    return result("incompatible", "The selected Lua file sets unknown LuaJIT bytecode "
      .. "flags; the LuaJIT loader will reject it.")
  end

  local strip = has_flag(flags, 2)
  if not strip then
    local name_size, name_position = uleb(bytes, next_position)
    if name_size == nil then
      if name_position == "overflow" or name_position == "overlong" then
        return result("unavailable", "The LuaJIT chunk-name length exceeds the diagnostic "
          .. "parser's 32-bit encoding budget; compatibility is unknown.")
      end
      return incomplete(file_size, bytes, #bytes + 1, "LuaJIT chunk-name header")
    end
    local after_name = name_position + name_size - 1
    if after_name > #bytes then
      return incomplete(file_size, bytes, after_name, "LuaJIT chunk-name header")
    end
    next_position = after_name + 1
  end

  local reference = runtime.bytecode_reference
  if type(reference) ~= "string" or #reference < 5 then
    return result("unavailable", "This LuaJIT runtime did not provide a bytecode reference; "
      .. "compatibility is unknown.")
  end
  local reference_flags = uleb(reference, 5)
  if reference_flags == nil then
    return result("unavailable", "This LuaJIT runtime's bytecode reference flags could not "
      .. "be parsed; compatibility is unknown.")
  end
  if has_flag(flags, 8) ~= has_flag(reference_flags, 8) then
    return result("incompatible", "The selected Lua file uses a LuaJIT FR2 mode that does "
      .. "not match this runtime; the LuaJIT loader will reject it.")
  end
  if has_flag(flags, 4) and runtime.ffi_available ~= true then
    return result("unavailable", "The selected LuaJIT bytecode requires FFI. No FFI provider "
      .. "was observed; the runtime's built-in FFI capability is unknown.")
  end
  if type(file_size) == "number" and file_size < next_position then
    return incomplete(file_size, bytes, next_position, "chunk")
  end
  return result("compatible", "The selected Lua file's LuaJIT bytecode header format and "
    .. "checked compatibility flags match this runtime. The remaining chunk was not validated.")
end

local function first_payload(bytes, file_size, runtime)
  local position = 1
  local jit = runtime.family == "LuaJIT"
  local bom = "\239\187\191"
  if jit or runtime.minor >= 2 then
    if bytes:sub(1, 3) == bom then
      position = 4
    elseif #bytes < 3 and #bytes > 0 and bom:sub(1, #bytes) == bytes
      and (not file_size or file_size > #bytes) then
      return nil, nil, "The prefix ended inside a possible UTF-8 BOM."
    end
  end
  if jit and bytes:sub(position) == "#" and (not file_size or file_size > #bytes) then
    return nil, nil, "The prefix ended inside a possible LuaJIT shebang."
  end
  local shebang = jit and bytes:sub(position, position + 1) == "#!"
    or not jit and bytes:sub(position, position) == "#"
  if shebang then
    local newline = bytes:find(jit and "[\r\n]" or "\n", position)
    if newline == nil then
      if file_size and file_size <= #bytes then return #bytes + 1, 0 end
      return nil, nil, "The first line extends beyond the bounded prefix."
    end
    position = newline + 1
    if jit then
      local a, b = bytes:byte(newline, newline + 1)
      if a ~= b and (b == 10 or b == 13) then position = position + 1 end
    elseif runtime.minor == 1 and bytes:byte(position) == 27
      and bytes:find("\27", 1, true) < newline then
      return nil, nil, "An earlier binary marker in the interpreter line makes the header ambiguous."
    end
  end
  if position > #bytes and (not file_size or file_size > #bytes) then
    return nil, nil, "The first payload byte was not visible in the bounded prefix."
  end
  local remaining = type(file_size) == "number"
      and math.max(0, file_size - position + 1) or nil
  return position, remaining
end

function M.inspect(bytes, file_size, runtime)
  if type(bytes) ~= "string" then
    return result("unavailable", "The selected Lua file's bounded prefix could not be read; "
      .. "source-versus-bytecode status is unknown.")
  end
  if type(runtime) ~= "table" then
    return result("unavailable", "Runtime bytecode capabilities are unavailable.")
  end
  if runtime.family ~= "LuaJIT" and (runtime.family ~= "PUC Lua"
    or type(runtime.minor) ~= "number" or runtime.minor < 1 or runtime.minor > 5
    or runtime.minor ~= math.floor(runtime.minor)) then
    return result("unavailable", "The runtime has no verified bytecode header model.")
  end
  if file_size ~= nil and (type(file_size) ~= "number" or file_size < 0
    or file_size < #bytes or file_size ~= math.floor(file_size)) then
    return result("unavailable", "The prefix does not match the recorded file size.")
  end
  bytes = bytes:sub(1, M.PREFIX_BYTES)
  local position, remaining_size, prelude_limit = first_payload(bytes, file_size, runtime)
  if position == nil then return result("unavailable", prelude_limit) end
  if runtime.family == "LuaJIT" and position > 1 and bytes:byte(position) == 27 then
    return result("incompatible", "The LuaJIT loader rejects bytecode after a BOM or shebang.")
  end
  bytes = bytes:sub(position)
  file_size = remaining_size
  if bytes:byte(1) ~= 0x1b then return result("source") end
  if runtime.family == "LuaJIT" then
    return inspect_luajit(bytes, file_size, runtime)
  end
  return inspect_puc(bytes, file_size, runtime)
end

return M
