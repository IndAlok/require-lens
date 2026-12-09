-- Byte-safe shared helpers for Require Lens.
-- Runs unchanged on PUC Lua 5.1-5.5 and LuaJIT 2.1. No `global` identifier,
-- no assignment to a `for` control variable and no <const>/<close> attributes.

local M = {}

local byte = string.byte
local char = string.char
local sub = string.sub
local fmt = string.format

-- Raise an error that the CLI turns into a usage/tool error (exit 2).
function M.fail(kind, message)
  error({ rl_fail = true, kind = kind, message = message }, 0)
end

-- Byte-exact POSIX single-quote escaping for a fixed shell command template.
-- The result is always one shell word whose value is exactly `s`.
function M.shellquote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function is_cont(b)
  return b ~= nil and b >= 0x80 and b <= 0xBF
end

-- Decode one UTF-8 sequence at position i.
-- Returns the codepoint, its byte length, and a validity flag. An invalid
-- leading byte consumes exactly one byte so every byte is classified once.
local function utf8_one(s, i)
  local b1 = byte(s, i)
  if b1 == nil then
    return nil, 0, false
  end
  if b1 < 0x80 then
    return b1, 1, true
  end
  if b1 >= 0xC2 and b1 <= 0xDF then
    local b2 = byte(s, i + 1)
    if is_cont(b2) then
      return (b1 - 0xC0) * 0x40 + (b2 - 0x80), 2, true
    end
    return nil, 1, false
  end
  if b1 >= 0xE0 and b1 <= 0xEF then
    local b2, b3 = byte(s, i + 1), byte(s, i + 2)
    if is_cont(b2) and is_cont(b3)
      and not (b1 == 0xE0 and b2 < 0xA0)
      and not (b1 == 0xED and b2 > 0x9F) then
      return (b1 - 0xE0) * 0x1000 + (b2 - 0x80) * 0x40 + (b3 - 0x80), 3, true
    end
    return nil, 1, false
  end
  if b1 >= 0xF0 and b1 <= 0xF4 then
    local b2, b3, b4 = byte(s, i + 1), byte(s, i + 2), byte(s, i + 3)
    if is_cont(b2) and is_cont(b3) and is_cont(b4)
      and not (b1 == 0xF0 and b2 < 0x90)
      and not (b1 == 0xF4 and b2 > 0x8F) then
      return (b1 - 0xF0) * 0x40000 + (b2 - 0x80) * 0x1000
        + (b3 - 0x80) * 0x40 + (b4 - 0x80), 4, true
    end
    return nil, 1, false
  end
  return nil, 1, false
end

M.utf8_one = utf8_one

function M.is_valid_utf8(s)
  local i = 1
  local n = #s
  while i <= n do
    local _, len, ok = utf8_one(s, i)
    if not ok then
      return false
    end
    i = i + len
  end
  return true
end

function M.hex(s)
  return (s:gsub(".", function(c)
    return fmt("%02x", byte(c))
  end))
end

function M.unhex(s)
  if #s % 2 ~= 0 or s:find("[^0-9a-fA-F]") then
    return nil
  end
  return (s:gsub("%x%x", function(pair)
    return char(tonumber(pair, 16))
  end))
end

local SHORT_ESCAPES = {
  [8] = "\\b", [9] = "\\t", [10] = "\\n",
  [12] = "\\f", [13] = "\\r",
}

-- JSON string body (without surrounding quotes). Invalid UTF-8 bytes become
-- U+FFFD. Returns the escaped body and whether any invalid byte was replaced.
function M.json_escape(s)
  local out = {}
  local invalid = false
  local i = 1
  local n = #s
  while i <= n do
    local b = byte(s, i)
    if b < 0x80 then
      if b == 0x22 then
        out[#out + 1] = '\\"'
      elseif b == 0x5C then
        out[#out + 1] = "\\\\"
      elseif SHORT_ESCAPES[b] then
        out[#out + 1] = SHORT_ESCAPES[b]
      elseif b < 0x20 then
        out[#out + 1] = fmt("\\u%04x", b)
      else
        out[#out + 1] = char(b)
      end
      i = i + 1
    else
      local _, len, ok = utf8_one(s, i)
      if ok then
        out[#out + 1] = sub(s, i, i + len - 1)
        i = i + len
      else
        out[#out + 1] = "\239\191\189" -- U+FFFD
        invalid = true
        i = i + 1
      end
    end
  end
  return table.concat(out), invalid
end

local function is_bidi_control(cp)
  return (cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2066 and cp <= 0x2069)
end

-- Terminal-safe display form of a byte string. Control bytes, C1 controls,
-- bidi controls, invalid UTF-8 bytes and backslashes become visible escapes.
function M.to_display(s)
  local out = {}
  local i = 1
  local n = #s
  while i <= n do
    local b = byte(s, i)
    if b == 0x5C then
      out[#out + 1] = "\\\\"
      i = i + 1
    elseif b < 0x80 then
      if b < 0x20 or b == 0x7F then
        out[#out + 1] = fmt("\\x%02x", b)
      else
        out[#out + 1] = char(b)
      end
      i = i + 1
    else
      local cp, len, ok = utf8_one(s, i)
      if ok and cp ~= nil and cp >= 0x80 and cp <= 0x9F then
        out[#out + 1] = fmt("\\u%04x", cp)
        i = i + len
      elseif ok and cp ~= nil and is_bidi_control(cp) then
        out[#out + 1] = fmt("\\u%04x", cp)
        i = i + len
      elseif ok then
        out[#out + 1] = sub(s, i, i + len - 1)
        i = i + len
      else
        out[#out + 1] = fmt("\\x%02x", b)
        i = i + 1
      end
    end
  end
  return table.concat(out)
end

-- Minimal insertion-ordered key/value container for deterministic output.
function M.ordered()
  return { _order = {}, _values = {} }
end

function M.ordered_set(container, key, value)
  if container._values[key] == nil then
    container._order[#container._order + 1] = key
  end
  container._values[key] = value
end

function M.ordered_get(container, key)
  return container._values[key]
end

function M.ordered_pairs(container)
  local i = 0
  return function()
    i = i + 1
    local key = container._order[i]
    if key == nil then
      return nil
    end
    return key, container._values[key]
  end
end

-- Read at most `limit` bytes using an injected open function. Returns the
-- bytes read, or nil plus an error string. Never reads more than `limit`.
function M.readfile_bytes(opener, path, limit, mode)
  local handle, err = opener(path, mode or "rb")
  if not handle then
    return nil, err
  end
  local data = handle:read(limit)
  handle:close()
  if data == nil then
    data = ""
  end
  return data
end

return M
