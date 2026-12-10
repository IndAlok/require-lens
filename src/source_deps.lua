-- Bounded lexical evidence for direct require calls. This is deliberately not
-- an AST or a claim that every runtime dependency has been found.

local M = {}

M.MAX_SOURCE_BYTES = 1024 * 1024
M.MAX_TOKENS = 200000
M.MAX_LITERAL_CALLS = 16
M.MAX_MODULE_BYTES = 255

local function is_space(byte)
  return byte == 32 or (byte >= 9 and byte <= 13)
end

local function is_ascii_start(byte)
  return (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)
    or byte == 95
end

local function is_ascii_continue(byte)
  return is_ascii_start(byte) or (byte >= 48 and byte <= 57)
end

local function is_identifier_byte(byte)
  return is_ascii_continue(byte) or byte >= 128
end

local function valid_module_name(name)
  local length = #name
  if length == 0 or length > M.MAX_MODULE_BYTES
    or name:sub(1, 1) == "." or name:sub(-1) == "."
    or name:find("..", 1, true) ~= nil then
    return false
  end
  local component_start = true
  for index = 1, length do
    local byte = name:byte(index)
    if byte == 46 then
      if component_start then return false end
      component_start = true
    elseif is_ascii_continue(byte) or byte == 45 then
      component_start = false
    else
      return false
    end
  end
  return not component_start
end

local function long_open(source, index)
  if source:byte(index) ~= 91 then return nil end
  local cursor = index + 1
  while source:byte(cursor) == 61 do cursor = cursor + 1 end
  if source:byte(cursor) ~= 91 then return nil end
  local equals = source:sub(index + 1, cursor - 1)
  return cursor + 1, "]" .. equals .. "]"
end

local modern_escapes = _VERSION ~= "Lua 5.1" or type(rawget(_G, "jit")) == "table"

local function after_newline(source, index)
  local byte = source:byte(index)
  if byte ~= 10 and byte ~= 13 then return index end
  local next_byte = source:byte(index + 1)
  if next_byte ~= byte and (next_byte == 10 or next_byte == 13) then return index + 2 end
  return index + 1
end

local function escaped_name(source, first, last)
  local bytes, index = {}, first
  while index <= last do
    local byte = source:byte(index)
    index = index + 1
    if byte == 92 then
      byte = source:byte(index)
      index = index + 1
      if byte >= 48 and byte <= 57 then
        local value = byte - 48
        for _ = 1, 2 do
          local digit = source:byte(index)
          if not digit or digit < 48 or digit > 57 then break end
          value = value * 10 + digit - 48
          index = index + 1
        end
        byte = value
      elseif modern_escapes and byte == 120 then
        local digits = source:sub(index, index + 1)
        if not digits:match("^%x%x$") then return nil end
        byte, index = tonumber(digits, 16), index + 2
      elseif modern_escapes and byte == 117 then
        if source:byte(index) ~= 123 then return nil end
        index = index + 1
        local start, value = index, 0
        while index <= last and source:byte(index) ~= 125 do
          local digit = tonumber(source:sub(index, index), 16)
          if not digit then return nil end
          value = value * 16 + digit
          if value > 127 then return nil end
          index = index + 1
        end
        if index == start or index > last then return nil end
        byte, index = value, index + 1
      elseif modern_escapes and byte == 122 then
        while index <= last and is_space(source:byte(index)) do index = index + 1 end
        byte = nil
      elseif modern_escapes or string.find("abfnrtv", string.char(byte), 1, true) then
        return nil
      end
    end
    if byte then
      if not (is_ascii_continue(byte) or byte == 45 or byte == 46)
        or #bytes >= M.MAX_MODULE_BYTES then return nil end
      bytes[#bytes + 1] = string.char(byte)
    end
  end
  return table.concat(bytes)
end

local function lexical_scan(source)
  local length = #source
  local index, line, tokens = 1, 1, 0
  local truncated = false

  local function advance(last)
    while index <= last do
      local byte = source:byte(index)
      if byte == 10 or byte == 13 then
        line = line + 1
        index = after_newline(source, index)
      else
        index = index + 1
      end
    end
  end

  local function skip_space_and_comments()
    while index <= length do
      local byte = source:byte(index)
      if is_space(byte) then
        advance(index)
      elseif byte == 45 and source:byte(index + 1) == 45 then
        local body_start = index + 2
        local body_after, closing = long_open(source, body_start)
        if body_after ~= nil then
          local close_start = source:find(closing, body_after, true)
          if close_start == nil then
            advance(length)
            return false
          end
          advance(close_start + #closing - 1)
        else
          local newline = source:find("[\r\n]", body_start)
          if newline == nil then
            advance(length)
          else
            advance(newline - 1)
          end
        end
      else
        return true
      end
    end
    return true
  end

  local function next_token()
    if not skip_space_and_comments() then return "invalid", nil, line end
    if index > length then return "eof", nil, line end
    tokens = tokens + 1
    if tokens > M.MAX_TOKENS then
      truncated = true
      return "eof", nil, line
    end

    local start, start_line = index, line
    local byte = source:byte(index)
    if byte == 34 or byte == 39 then
      local quote = byte
      local cursor = index + 1
      local plain = true
      while cursor <= length do
        local current = source:byte(cursor)
        if current == quote then
          local value
          if plain then
            if cursor - index - 1 <= M.MAX_MODULE_BYTES then
              value = source:sub(index + 1, cursor - 1)
            end
          else
            value = { first = index + 1, last = cursor - 1 }
          end
          advance(cursor)
          return "string", value, start_line
        elseif current == 92 then
          plain = false
          cursor = cursor + 1
          local escaped = source:byte(cursor)
          if escaped == 10 or escaped == 13 then
            cursor = after_newline(source, cursor)
          elseif modern_escapes and escaped == 122 then
            cursor = cursor + 1
            while cursor <= length and is_space(source:byte(cursor)) do cursor = cursor + 1 end
          else
            cursor = cursor + 1
          end
        elseif current == 10 or current == 13 then
          return "invalid", nil, start_line
        else
          cursor = cursor + 1
        end
      end
      return "invalid", nil, start_line
    end

    if byte == 91 then
      local body_after, closing = long_open(source, index)
      if body_after ~= nil then
        local close_start = source:find(closing, body_after, true)
        if close_start == nil then return "invalid", nil, start_line end
        local body_start = after_newline(source, body_after)
        local value
        if close_start - body_start <= M.MAX_MODULE_BYTES then
          value = source:sub(body_start, close_start - 1)
        end
        advance(close_start + #closing - 1)
        return "string", value, start_line
      end
    end

    if is_ascii_start(byte) or byte >= 128 then
      local cursor = index + 1
      while cursor <= length and is_identifier_byte(source:byte(cursor)) do
        cursor = cursor + 1
      end
      local value = source:sub(index, cursor - 1)
      advance(cursor - 1)
      return "identifier", value, start_line
    end

    if (byte == 46 or byte == 58) and source:byte(index + 1) == byte then
      local last = index + (byte == 46 and source:byte(index + 2) == 46 and 2 or 1)
      advance(last)
      return "symbol", source:sub(start, last), start_line
    end
    advance(index)
    return "symbol", source:sub(start, start), start_line
  end

  return next_token, function() return truncated end
end

local function scanner(source)
  local next_token, was_truncated = lexical_scan(source)
  local queue, head, tail = {}, 1, 0
  local previous = nil
  local result = {
    literal_requires = {},
    dynamic_calls = 0,
    unsupported_literals = 0,
    truncated = false,
  }

  local function peek(offset)
    local wanted = head + offset - 1
    while wanted > tail do
      local kind, value, line = next_token()
      tail = tail + 1
      queue[tail] = { kind = kind, value = value, line = line }
      if kind == "eof" or kind == "invalid" then break end
    end
    return queue[wanted] or { kind = "eof" }
  end

  local function take()
    local token = peek(1)
    if token.kind ~= "eof" and token.kind ~= "invalid" then
      queue[head] = nil
      head = head + 1
    end
    previous = token
    if head > 1024 then
      local compacted = {}
      for old_index = head, tail do
        compacted[old_index - head + 1] = queue[old_index]
      end
      tail = tail - head + 1
      head = 1
      queue = compacted
    end
    return token
  end

  local function add_literal(token)
    local name = token.value
    if type(name) == "table" then name = escaped_name(source, name.first, name.last) end
    if name == nil or not valid_module_name(name) then
      result.unsupported_literals = result.unsupported_literals + 1
      return
    end
    if #result.literal_requires >= M.MAX_LITERAL_CALLS then
      result.truncated = true
      return
    end
    result.literal_requires[#result.literal_requires + 1] = {
      module = name,
      line = token.line,
    }
  end

  while true do
    local prior = previous
    local token = take()
    if token.kind == "invalid" then
      result.truncated = true
      break
    end
    if token.kind == "eof" then break end

    if token.kind == "identifier" and token.value == "require"
      and not (prior and prior.kind == "symbol"
        and (prior.value == "." or prior.value == ":"))
      and not (prior and prior.kind == "identifier" and prior.value == "function") then
      local first = peek(1)
      if first.kind == "string" then
        add_literal(take())
      elseif first.kind == "symbol" and first.value == "(" then
        local argument = peek(2)
        if argument.kind == "string" then
          local after_argument = peek(3)
          if after_argument.kind == "symbol"
            and (after_argument.value == ")" or after_argument.value == ",") then
            take()
            add_literal(take())
            if after_argument.value == ")" then take() end
          else
            result.dynamic_calls = result.dynamic_calls + 1
          end
        else
          result.dynamic_calls = result.dynamic_calls + 1
        end
      elseif first.kind == "symbol" and first.value == "{" then
        result.dynamic_calls = result.dynamic_calls + 1
      end
    end
  end

  result.truncated = result.truncated or was_truncated()
  return result
end

function M.scan(source)
  if type(source) ~= "string" then
    return nil, "source must be a string"
  end
  if #source > M.MAX_SOURCE_BYTES then
    return nil, "source exceeds the 1 MiB scan budget"
  end
  return scanner(source)
end

return M
