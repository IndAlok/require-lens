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

local function lexical_scan(source)
  local length = #source
  local index, line, tokens = 1, 1, 0
  local truncated = false

  local function advance(last)
    local cursor = index
    while cursor <= last do
      local byte = source:byte(cursor)
      if byte == 13 then
        line = line + 1
        if source:byte(cursor + 1) == 10 then
          if cursor + 1 <= last then
            cursor = cursor + 1
          else
            last = last + 1
            cursor = cursor + 1
          end
        end
      elseif byte == 10 then
        line = line + 1
      end
      cursor = cursor + 1
    end
    index = last + 1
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
          local newline = source:find("\n", body_start, true)
          local carriage = source:find("\r", body_start, true)
          if newline == nil or (carriage ~= nil and carriage < newline) then
            newline = carriage
          end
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
          local value = plain and source:sub(index + 1, cursor - 1) or nil
          advance(cursor)
          return "string", value, start_line
        elseif current == 92 then
          plain = false
          cursor = cursor + 2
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
        local body_start = body_after
        if source:byte(body_start) == 10 then body_start = body_start + 1 end
        local value = source:sub(body_start, close_start - 1)
        if value:find("[\r\n]" ) then value = nil end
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
    if token.value == nil or not valid_module_name(token.value) then
      result.unsupported_literals = result.unsupported_literals + 1
      return
    end
    if #result.literal_requires >= M.MAX_LITERAL_CALLS then
      result.truncated = true
      return
    end
    result.literal_requires[#result.literal_requires + 1] = {
      module = token.value,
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
