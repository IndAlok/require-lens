-- Cooperative diagnostics for an initialized Lua process.
-- Snapshotting is passive; probe_searchers and tracing execute application code.

local globals = type(_G) == "table" and _G or {}
local rawget_value = rawget
local rawequal_value = rawequal
local rawset_value = rawset
local next_value = next
local type_value = type
local sort = table.sort
local table_concat = table.concat
local ipairs_values = ipairs
local unpack_values = table.unpack or unpack
local coroutine_running = type(coroutine) == "table" and rawget(coroutine, "running")
local math_min = math.min
local math_floor = math.floor
local math_max = math.max
local math_huge = math.huge
local os_table = rawget_value(globals, "os")
local os_clock = type_value(os_table) == "table" and rawget_value(os_table, "clock") or nil
local string_sub = string.sub
local string_gsub = string.gsub
local string_find = string.find
local string_byte = string.byte
local debug_table = rawget_value(globals, "debug")
local debug_getinfo = type_value(debug_table) == "table"
  and rawget_value(debug_table, "getinfo") or nil
local debug_getregistry = type_value(debug_table) == "table"
  and rawget_value(debug_table, "getregistry") or nil
local pack_select = select
local protected_call = pcall
local raise = error
local tostring_value = tostring
local string_format = string.format
local string_char = string.char
local number_value = tonumber
local setmetatable_value = setmetatable
local decimal_separator = string_sub(string_format("%.1f", 1.5), 2, -2)
local math_type = type_value(math) == "table" and rawget_value(math, "type") or nil

local M = { API_VERSION = 1 }
local JSON_NULL = {}
local JSON_ARRAYS = setmetatable_value({}, { __mode = "k" })
M.null = JSON_NULL
local ADAPTER_API_VERSION = 1
local ADAPTER_LIMIT = 32
local SNAPSHOT_STRING_LIMIT = 65536
local SNAPSHOT_NAME_LIMIT = 4096
local SNAPSHOT_NAME_BYTES = 1024 * 1024
local SNAPSHOT_DIFF_STRING_LIMIT = 4096
local SNAPSHOT_CWD_LIMIT = 4096
local SNAPSHOT_ENV_VALUE_LIMIT = 65536
local SNAPSHOT_CONTEXT_ENVIRONMENT_LIMIT = 12
local SNAPSHOT_CONTEXT_ENVIRONMENT_NAMES = {
  LUA_PATH = true, LUA_CPATH = true,
}
local SNAPSHOT_CONTEXT_ENVIRONMENT_ORDER = { "LUA_PATH", "LUA_CPATH" }
for minor = 1, 5 do
  local path_name = string_format("LUA_PATH_5_%d", minor)
  local cpath_name = string_format("LUA_CPATH_5_%d", minor)
  SNAPSHOT_CONTEXT_ENVIRONMENT_NAMES[path_name] = true
  SNAPSHOT_CONTEXT_ENVIRONMENT_NAMES[cpath_name] = true
  SNAPSHOT_CONTEXT_ENVIRONMENT_ORDER[#SNAPSHOT_CONTEXT_ENVIRONMENT_ORDER + 1] = path_name
  SNAPSHOT_CONTEXT_ENVIRONMENT_ORDER[#SNAPSHOT_CONTEXT_ENVIRONMENT_ORDER + 1] = cpath_name
end
local ADAPTER_CALLBACKS = {
  "identify", "snapshot", "inspect", "enrich", "cache", "findings",
}

local registered_adapters = {}
local adapter_count = 0

local function bytewise_less(a, b)
  for i = 1, math_min(#a, #b) do
    local left, right = string_byte(a, i), string_byte(b, i)
    if left ~= right then return left < right end
  end
  return #a < #b
end

local function json_array(value)
  local result = value
  if result == nil then result = {} end
  if type_value(result) ~= "table" then return nil end
  JSON_ARRAYS[result] = true
  return result
end

M.array = json_array

local valid_utf8

local function json_copy(value, state, depth)
  if rawequal_value(value, JSON_NULL) then return JSON_NULL end
  local value_type = type_value(value)
  if value_type == "nil" or value_type == "boolean" then return value end
  if value_type == "string" then
    if #value > state.string_limit then return nil, "string limit exceeded" end
    if not valid_utf8(value) then return nil, "string is not valid UTF-8" end
    state.bytes = state.bytes + #value
    if state.bytes > state.byte_limit then return nil, "byte limit exceeded" end
    return value
  end
  if value_type == "number" then
    if value ~= value or value == math_huge or value == -math_huge then
      return nil, "non-finite number"
    end
    return value
  end
  if value_type ~= "table" then return nil, "unsupported value type: " .. value_type end
  if depth >= state.depth_limit then return nil, "nesting limit exceeded" end
  if state.nodes >= state.node_limit then return nil, "node limit exceeded" end
  if state.seen[value] then return nil, "cyclic table" end
  state.nodes = state.nodes + 1
  state.seen[value] = true
  local array_hint = JSON_ARRAYS[value] == true
  local result = array_hint and json_array() or {}
  local key_kind, numeric_count, max_numeric = nil, 0, 0
  local key, child = next_value(value)
  while not rawequal_value(key, nil) do
    local key_type = type_value(key)
    if key_type ~= "string" and not (key_type == "number" and key >= 1
      and key <= state.index_limit and key == math_floor(key) and key ~= math_huge) then
      state.seen[value] = nil
      return nil, "unsupported table key type"
    end
    if key_kind ~= nil and key_kind ~= key_type then
      state.seen[value] = nil
      return nil, "mixed table key types"
    end
    key_kind = key_type
    state.entries = state.entries + 1
    if state.entries > state.entry_limit then
      state.seen[value] = nil
      return nil, "entry limit exceeded"
    end
    if key_type == "string" and #key > state.string_limit then
      state.seen[value] = nil
      return nil, "key string limit exceeded"
    end
    if key_type == "string" then
      if not valid_utf8(key) then
        state.seen[value] = nil
        return nil, "key is not valid UTF-8"
      end
      state.bytes = state.bytes + #key
      if state.bytes > state.byte_limit then
        state.seen[value] = nil
        return nil, "byte limit exceeded"
      end
    else
      numeric_count = numeric_count + 1
      if key > max_numeric then max_numeric = key end
    end
    local copied, err = json_copy(child, state, depth + 1)
    if err ~= nil then
      state.seen[value] = nil
      return nil, err
    end
    result[key] = copied
    key, child = next_value(value, key)
  end
  state.seen[value] = nil
  if numeric_count > 0 and max_numeric ~= numeric_count then
    return nil, "sparse array"
  end
  if array_hint and key_kind == "string" then
    return nil, "array contains object keys"
  end
  if numeric_count > 0 then JSON_ARRAYS[result] = true end
  return result
end

local function copy_metadata(value)
  return json_copy(value, {
    seen = {}, nodes = 0, node_limit = 128, depth_limit = 8,
    entries = 0, entry_limit = 256, index_limit = 100000,
    bytes = 0, byte_limit = 65536, string_limit = 1024,
  }, 0)
end

local function valid_adapter_id(id)
  if type_value(id) ~= "string" or #id < 1 or #id > 128 then return false end
  for index = 1, #id do
    local byte = string_byte(id, index)
    local valid = (byte >= 48 and byte <= 57)
      or (byte >= 65 and byte <= 90)
      or (byte >= 97 and byte <= 122)
      or (index > 1 and (byte == 45 or byte == 46 or byte == 95))
    if not valid then return false end
  end
  local first = string_byte(id, 1)
  return (first >= 48 and first <= 57)
    or (first >= 65 and first <= 90) or (first >= 97 and first <= 122)
end

local function adapter_listing()
  local result = json_array()
  for id, record in next_value, registered_adapters do
    local operations = json_array()
    for _, operation in ipairs_values(ADAPTER_CALLBACKS) do
      if record.callbacks[operation] ~= nil then
        operations[#operations + 1] = operation
      end
    end
    local semantics = copy_metadata(record.semantics)
    local limitations = copy_metadata(record.limitations)
    result[#result + 1] = {
      id = id,
      api_version = ADAPTER_API_VERSION,
      label = record.label,
      operations = operations,
      semantics = semantics,
      limitations = limitations,
    }
  end
  sort(result, function(a, b) return bytewise_less(a.id, b.id) end)
  return result
end

local function pack(...)
  return { n = pack_select("#", ...), ... }
end

local function field_options(options, key)
  if type_value(options) == "table" then return rawget_value(options, key) end
  return nil
end

local function bounded_integer(value, fallback, maximum)
  if type_value(value) ~= "number" or value ~= value or value == math_huge
    or value == -math_huge or value < 1 then
    return fallback
  end
  value = math_floor(value)
  if value > maximum then return maximum end
  return value
end

local function continuation(byte)
  return byte ~= nil and byte >= 128 and byte <= 191
end

valid_utf8 = function(value)
  local index = 1
  while index <= #value do
    local first = string_byte(value, index)
    if first < 128 then
      index = index + 1
    elseif first >= 194 and first <= 223 then
      if not continuation(string_byte(value, index + 1)) then return false end
      index = index + 2
    elseif first == 224 then
      local second, third = string_byte(value, index + 1), string_byte(value, index + 2)
      if second == nil or second < 160 or second > 191 or not continuation(third) then
        return false
      end
      index = index + 3
    elseif (first >= 225 and first <= 236) or (first >= 238 and first <= 239) then
      if not continuation(string_byte(value, index + 1))
        or not continuation(string_byte(value, index + 2)) then return false end
      index = index + 3
    elseif first == 237 then
      local second, third = string_byte(value, index + 1), string_byte(value, index + 2)
      if second == nil or second < 128 or second > 159 or not continuation(third) then
        return false
      end
      index = index + 3
    elseif first == 240 then
      local second = string_byte(value, index + 1)
      if second == nil or second < 144 or second > 191
        or not continuation(string_byte(value, index + 2))
        or not continuation(string_byte(value, index + 3)) then return false end
      index = index + 4
    elseif first >= 241 and first <= 243 then
      if not continuation(string_byte(value, index + 1))
        or not continuation(string_byte(value, index + 2))
        or not continuation(string_byte(value, index + 3)) then return false end
      index = index + 4
    elseif first == 244 then
      local second = string_byte(value, index + 1)
      if second == nil or second < 128 or second > 143
        or not continuation(string_byte(value, index + 2))
        or not continuation(string_byte(value, index + 3)) then return false end
      index = index + 4
    else
      return false
    end
  end
  return true
end

local function observed_string(value, limit)
  if #value <= limit then
    if valid_utf8(value) then return value, false, false end
    return nil, true, false
  end
  local stop = limit
  if continuation(string_byte(value, stop + 1)) then
    local lead = stop
    while lead > 1 and lead > stop - 3 and continuation(string_byte(value, lead)) do lead = lead - 1 end
    local first = string_byte(value, lead)
    local width = first >= 240 and 4 or first >= 224 and 3 or first >= 194 and 2 or 1
    if lead + width - 1 > stop then
      if not valid_utf8(string_sub(value, lead, lead + width - 1)) then return nil, true, true end
      stop = lead - 1
    end
  end
  local prefix = string_sub(value, 1, stop)
  if not valid_utf8(prefix) then return nil, true, true end
  return prefix, false, true
end

local function utf8_codepoint(value)
  if value <= 127 then return string_char(value) end
  if value <= 2047 then
    return string_char(192 + math_floor(value / 64), 128 + value % 64)
  end
  if value <= 65535 then
    return string_char(224 + math_floor(value / 4096),
      128 + math_floor(value / 64) % 64, 128 + value % 64)
  end
  return string_char(240 + math_floor(value / 262144),
    128 + math_floor(value / 4096) % 64,
    128 + math_floor(value / 64) % 64, 128 + value % 64)
end

local function json_limits(options)
  return {
    string_limit = bounded_integer(field_options(options, "string_limit"), 65536, 1024 * 1024),
    byte_limit = bounded_integer(field_options(options, "byte_limit"), 8 * 1024 * 1024,
      32 * 1024 * 1024),
    node_limit = bounded_integer(field_options(options, "node_limit"), 10000, 100000),
    depth_limit = bounded_integer(field_options(options, "depth_limit"), 32, 64),
    entry_limit = bounded_integer(field_options(options, "entry_limit"), 100000, 1000000),
    index_limit = bounded_integer(field_options(options, "entry_limit"), 100000, 1000000),
  }
end

local function append_json(out, state, value)
  state.output_bytes = state.output_bytes + #value
  if state.output_bytes > state.output_limit then return false end
  out[#out + 1] = value
  return true
end

local function quote_json(value, out, state)
  if not valid_utf8(value) then return false, "string is not valid UTF-8" end
  if not append_json(out, state, '"') then return false, "JSON output limit exceeded" end
  local replacements = {
    [8] = "\\b", [9] = "\\t", [10] = "\\n", [12] = "\\f", [13] = "\\r",
  }
  for index = 1, #value do
    local byte = string_byte(value, index)
    local piece
    if byte == 34 then piece = '\\"'
    elseif byte == 92 then piece = "\\\\"
    elseif replacements[byte] ~= nil then piece = replacements[byte]
    elseif byte < 32 then piece = "\\u00" .. string_format("%02x", byte)
    else piece = string_sub(value, index, index) end
    if not append_json(out, state, piece) then return false, "JSON output limit exceeded" end
  end
  if not append_json(out, state, '"') then return false, "JSON output limit exceeded" end
  return true
end

local function encode_json_value(value, out, state, depth)
  if rawequal_value(value, JSON_NULL) then
    if not append_json(out, state, "null") then return false, "JSON output limit exceeded" end
  elseif type_value(value) == "nil" then
    return false, "nil is not a JSON value"
  elseif type_value(value) == "boolean" then
    if not append_json(out, state, value and "true" or "false") then
      return false, "JSON output limit exceeded"
    end
  elseif type_value(value) == "number" then
    if value ~= value or value == math_huge or value == -math_huge then
      return false, "non-finite number"
    end
    local encoded = math_type ~= nil and math_type(value) == "integer"
      and string_format("%d", value) or string_format("%.17g", value)
    if decimal_separator ~= "." then
      encoded = string_gsub(encoded, decimal_separator, ".")
    end
    if not append_json(out, state, encoded) then return false, "JSON output limit exceeded" end
  elseif type_value(value) == "string" then
    return quote_json(value, out, state)
  elseif type_value(value) == "table" then
    if depth >= state.depth_limit then return false, "nesting limit exceeded" end
    state.nodes = state.nodes + 1
    if state.nodes > state.node_limit then return false, "node limit exceeded" end
    local keys, kind, numeric_count, maximum = {}, nil, 0, 0
    local array_hint = JSON_ARRAYS[value] == true
    local key = next_value(value)
    while not rawequal_value(key, nil) do
      state.entries = state.entries + 1
      if state.entries > state.entry_limit then return false, "entry limit exceeded" end
      local key_type = type_value(key)
      if key_type == "string" then
        if kind == "number" then return false, "mixed table key types" end
        kind = "string"
        if #key > state.string_limit or not valid_utf8(key) then
          return false, "object key is invalid or exceeds the string limit"
        end
        keys[#keys + 1] = key
      elseif key_type == "number" and key >= 1 and key <= state.index_limit
        and key == math_floor(key) and key ~= math_huge then
        if kind == "string" then return false, "mixed table key types" end
        kind = "number"
        numeric_count = numeric_count + 1
        if key > maximum then maximum = key end
      else
        return false, "unsupported table key type"
      end
      key = next_value(value, key)
    end
    if kind == "number" and maximum ~= numeric_count then return false, "sparse array" end
    if array_hint and kind == "string" then return false, "array contains object keys" end
    local is_array = kind == "number" or array_hint
    if not append_json(out, state, is_array and "[" or "{") then
      return false, "JSON output limit exceeded"
    end
    if is_array then
      for index = 1, maximum do
        if index > 1 and not append_json(out, state, ",") then
          return false, "JSON output limit exceeded"
        end
        local ok, err = encode_json_value(rawget_value(value, index), out, state, depth + 1)
        if not ok then return false, err end
      end
      if not append_json(out, state, "]") then return false, "JSON output limit exceeded" end
    else
      sort(keys, bytewise_less)
      for index, name in ipairs_values(keys) do
        if index > 1 and not append_json(out, state, ",") then
          return false, "JSON output limit exceeded"
        end
        local ok, err = quote_json(name, out, state)
        if not ok then return false, err end
        if not append_json(out, state, ":") then return false, "JSON output limit exceeded" end
        ok, err = encode_json_value(rawget_value(value, name), out, state, depth + 1)
        if not ok then return false, err end
      end
      if not append_json(out, state, "}") then return false, "JSON output limit exceeded" end
    end
  else
    return false, "unsupported value type: " .. type_value(value)
  end
  return true
end

function M.encode_json(value, options)
  if type_value(value) == "nil" then return nil, "nil is not a JSON value" end
  local limits = json_limits(options)
  local copied, err = json_copy(value, {
    seen = {}, nodes = 0, node_limit = limits.node_limit,
    depth_limit = limits.depth_limit, entries = 0, entry_limit = limits.entry_limit,
    index_limit = limits.index_limit, bytes = 0, byte_limit = limits.byte_limit,
    string_limit = limits.string_limit,
  }, 0)
  if err ~= nil then return nil, err end
  local out = {}
  local state = {
    output_bytes = 0, output_limit = limits.byte_limit, nodes = 0,
    entries = 0,
    node_limit = limits.node_limit, entry_limit = limits.entry_limit,
    index_limit = limits.index_limit, string_limit = limits.string_limit,
    depth_limit = limits.depth_limit,
  }
  local ok, encode_error = encode_json_value(copied, out, state, 0)
  if not ok then return nil, encode_error end
  return table_concat(out)
end

local function parse_json(text, options)
  if type_value(text) ~= "string" then return nil, "JSON input must be a string" end
  local limits = json_limits(options)
  if #text > limits.byte_limit then return nil, "JSON input limit exceeded" end
  local index, nodes, entries = 1, 0, 0

  local function skip_space()
    while index <= #text do
      local byte = string_byte(text, index)
      if byte == 32 or byte == 9 or byte == 10 or byte == 13 then index = index + 1
      else break end
    end
  end

  local function parse_string()
    index = index + 1
    local pieces, segment, output_size = {}, index, 0
    while index <= #text do
      local byte = string_byte(text, index)
      if byte == 34 then
        if index > segment then pieces[#pieces + 1] = string_sub(text, segment, index - 1) end
        index = index + 1
        local value = table_concat(pieces)
        if #value > limits.string_limit then return nil, "JSON string limit exceeded" end
        if not valid_utf8(value) then return nil, "JSON string is not valid UTF-8" end
        return value
      elseif byte == 92 then
        if index > segment then
          local raw = string_sub(text, segment, index - 1)
          output_size = output_size + #raw
          pieces[#pieces + 1] = raw
        end
        local escape = string_byte(text, index + 1)
        local replacement
        if escape == 34 then replacement = '"'
        elseif escape == 92 then replacement = "\\"
        elseif escape == 47 then replacement = "/"
        elseif escape == 98 then replacement = string_char(8)
        elseif escape == 102 then replacement = string_char(12)
        elseif escape == 110 then replacement = "\n"
        elseif escape == 114 then replacement = "\r"
        elseif escape == 116 then replacement = "\t"
        elseif escape == 117 then
          local function hex4(position)
            local value = 0
            for offset = 0, 3 do
              local digit = string_byte(text, position + offset)
              if digit == nil then return nil end
              if digit >= 48 and digit <= 57 then digit = digit - 48
              elseif digit >= 65 and digit <= 70 then digit = digit - 55
              elseif digit >= 97 and digit <= 102 then digit = digit - 87
              else return nil end
              value = value * 16 + digit
            end
            return value
          end
          local codepoint = hex4(index + 2)
          if codepoint == nil then return nil, "invalid JSON Unicode escape" end
          index = index + 6
          if codepoint >= 55296 and codepoint <= 56319 then
            if string_sub(text, index, index + 1) ~= "\\u" then
              return nil, "unpaired JSON high surrogate"
            end
            local low = hex4(index + 2)
            if low == nil or low < 56320 or low > 57343 then
              return nil, "invalid JSON surrogate pair"
            end
            codepoint = 65536 + (codepoint - 55296) * 1024 + (low - 56320)
            index = index + 6
          elseif codepoint >= 56320 and codepoint <= 57343 then
            return nil, "unpaired JSON low surrogate"
          end
          replacement = utf8_codepoint(codepoint)
          pieces[#pieces + 1] = replacement
          output_size = output_size + #replacement
          segment = index
          if output_size > limits.string_limit then return nil, "JSON string limit exceeded" end
        else
          return nil, "invalid JSON string escape"
        end
        if escape ~= 117 then
          if replacement == nil then return nil, "incomplete JSON string escape" end
          pieces[#pieces + 1] = replacement
          output_size = output_size + #replacement
          index = index + 2
          segment = index
          if output_size > limits.string_limit then return nil, "JSON string limit exceeded" end
        end
      elseif byte < 32 then
        return nil, "unescaped control byte in JSON string"
      else
        index = index + 1
      end
    end
    return nil, "unterminated JSON string"
  end

  local parse_value
  parse_value = function(depth)
    skip_space()
    nodes = nodes + 1
    if nodes > limits.node_limit then return nil, "JSON node limit exceeded" end
    local first = string_byte(text, index)
    if first == 34 then return parse_string() end
    if first == 123 or first == 91 then
      if depth >= limits.depth_limit then return nil, "JSON nesting limit exceeded" end
      local is_object = first == 123
      local result, seen = is_object and {} or json_array(), {}
      index = index + 1
      skip_space()
      local close = is_object and 125 or 93
      if string_byte(text, index) == close then
        index = index + 1
        return result
      end
      while true do
        entries = entries + 1
        if entries > limits.entry_limit then return nil, "JSON entry limit exceeded" end
        if is_object then
          if string_byte(text, index) ~= 34 then return nil, "JSON object key must be a string" end
          local key, key_error = parse_string()
          if key == nil then return nil, key_error end
          if seen[key] then return nil, "duplicate JSON object key" end
          seen[key] = true
          skip_space()
          if string_byte(text, index) ~= 58 then return nil, "missing colon in JSON object" end
          index = index + 1
          local value, value_error = parse_value(depth + 1)
          if value == nil then return nil, value_error end
          result[key] = value
        else
          local value, value_error = parse_value(depth + 1)
          if value == nil then return nil, value_error end
          result[#result + 1] = value
        end
        skip_space()
        local byte = string_byte(text, index)
        if byte == close then
          index = index + 1
          return result
        end
        if byte ~= 44 then return nil, "expected comma or closing delimiter in JSON" end
        index = index + 1
        skip_space()
      end
    end
    if string_sub(text, index, index + 3) == "true" then index = index + 4; return true end
    if string_sub(text, index, index + 4) == "false" then index = index + 5; return false end
    if string_sub(text, index, index + 3) == "null" then index = index + 4; return JSON_NULL end

    local start = index
    if first == 45 then index = index + 1; first = string_byte(text, index) end
    if first == 48 then
      index = index + 1
      local next_byte = string_byte(text, index)
      if next_byte ~= nil and next_byte >= 48 and next_byte <= 57 then
        return nil, "leading zero in JSON number"
      end
    elseif first ~= nil and first >= 49 and first <= 57 then
      repeat index = index + 1; first = string_byte(text, index)
      until first == nil or first < 48 or first > 57
    else
      return nil, "invalid JSON value"
    end
    if string_byte(text, index) == 46 then
      index = index + 1
      first = string_byte(text, index)
      if first == nil or first < 48 or first > 57 then return nil, "invalid JSON fraction" end
      repeat index = index + 1; first = string_byte(text, index)
      until first == nil or first < 48 or first > 57
    end
    first = string_byte(text, index)
    if first == 69 or first == 101 then
      index = index + 1
      first = string_byte(text, index)
      if first == 43 or first == 45 then index = index + 1; first = string_byte(text, index) end
      if first == nil or first < 48 or first > 57 then return nil, "invalid JSON exponent" end
      repeat index = index + 1; first = string_byte(text, index)
      until first == nil or first < 48 or first > 57
    end
    local number_text = string_sub(text, start, index - 1)
    if decimal_separator ~= "." then
      number_text = string_gsub(number_text, "%.", decimal_separator)
    end
    local number = number_value(number_text)
    if number == nil or number ~= number or number == math_huge or number == -math_huge then
      return nil, "JSON number is outside the finite range"
    end
    return number
  end

  local value, err = parse_value(0)
  if value == nil then return nil, err end
  skip_space()
  if index <= #text then return nil, "trailing data after JSON value" end
  return value
end

function M.decode_json(text, options)
  return parse_json(text, options)
end

local function max_entries(options)
  return bounded_integer(field_options(options, "entry_limit"), 4096, 100000)
end

local function bounded_string(value, limit)
  if type_value(value) ~= "string" then return nil, false end
  if #value > limit then
    local prefix = observed_string(value, limit)
    return prefix or string_sub(value, 1, limit), true
  end
  return value, false
end

local function package_field()
  return rawget_value(globals, "_VERSION") == "Lua 5.1" and "loaders" or "searchers"
end

local function sequence_length(value, limit)
  local length = 0
  while length < limit do
    if rawequal_value(rawget_value(value, length + 1), nil) then
      return length, false, length + 1
    end
    length = length + 1
  end
  if rawequal_value(rawget_value(value, length + 1), nil) then
    return length, false, length + 1
  end
  return length, true, nil
end

local function has_searchers_after(searchers, terminator, limit)
  local scanned, key = 0, next_value(searchers)
  while not rawequal_value(key, nil) and scanned < limit do
    scanned = scanned + 1
    if type_value(key) == "number" and key > terminator
      and key == math_floor(key) then
      return true, false
    end
    key = next_value(searchers, key)
  end
  return false, not rawequal_value(key, nil)
end

local function function_description(value, include_debug_metadata)
  if type_value(value) ~= "function" then return nil end
  local result = { function_kind = "unknown" }
  if not include_debug_metadata then return result end
  if type_value(debug_getinfo) ~= "function" then return result end
  local ok, info = protected_call(debug_getinfo, value, "S")
  if not ok or type_value(info) ~= "table" then return result end
  local what = rawget_value(info, "what")
  if what == "Lua" then
    result.function_kind = "Lua"
  elseif what == "C" then
    result.function_kind = "C"
  end
  if include_debug_metadata then
    local source = rawget_value(info, "source")
    if type_value(source) == "string" then
      result.source = bounded_string(source, 4096)
      if #source > 4096 then result.source_truncated = true end
    end
    local line = rawget_value(info, "linedefined")
    if type_value(line) == "number" then result.definition_line = line end
  end
  return result
end

local function lua_type_name(value)
  return value == "nil" or value == "string" or value == "number"
    or value == "boolean" or value == "table" or value == "function"
    or value == "userdata" or value == "thread"
end

local function collect_named(table_value, limit)
  local result, count, scanned, bytes, truncated = json_array(), 0, 0, 0, false
  if type_value(table_value) ~= "table" then return result, false end
  local key, value = next_value(table_value)
  while not rawequal_value(key, nil) do
    scanned = scanned + 1
    if scanned > limit then
      truncated = true
      break
    end
    if type_value(key) == "string" and not lua_type_name(type_value(value)) then
      truncated = true
    elseif type_value(key) == "string" then
      count = count + 1
      if #key > SNAPSHOT_NAME_LIMIT or bytes + #key > SNAPSHOT_NAME_BYTES then
        truncated = true
        break
      end
      bytes = bytes + #key
      result[#result + 1] = {
        name = key,
        value_type = type_value(value),
        truthy = not not value,
      }
    end
    key, value = next_value(table_value, key)
    if scanned >= limit and not rawequal_value(key, nil) then
      truncated = true
      break
    end
  end
  sort(result, function(a, b) return bytewise_less(a.name, b.name) end)
  return result, truncated, count
end

local function describe_searchers(package_table, limit, include_debug_metadata)
  local field = package_field()
  local searchers = type_value(package_table) == "table"
    and rawget_value(package_table, field) or nil
  local result = {
    field = field, entries = json_array(), length = 0, truncated = false,
    terminated_at = nil, unreachable_entries = false,
    tail_scan_truncated = false,
  }
  if type_value(searchers) ~= "table" then return result end
  local length, truncated, terminator = sequence_length(searchers, limit)
  result.length = length
  result.truncated = truncated
  for index = 1, length do
    local value = rawget_value(searchers, index)
    local entry = {
      index = index,
      value_type = type_value(value),
      is_hole = false,
      reachable = true,
    }
    local description = function_description(value, include_debug_metadata)
    if description ~= nil then
      for key, item in next_value, description do entry[key] = item end
    end
    if lua_type_name(entry.value_type) then
      result.entries[#result.entries + 1] = entry
    else
      result.truncated = true
    end
  end
  if terminator ~= nil then
    result.terminated_at = terminator
    result.entries[#result.entries + 1] = {
      index = terminator, value_type = "nil", is_hole = true, reachable = false,
    }
    result.unreachable_entries, result.tail_scan_truncated = has_searchers_after(
      searchers, terminator, limit)
  end
  return result, searchers
end

function M.snapshot(options)
  local limit = max_entries(options)
  local package_table = rawget_value(globals, "package")
  local jit_table = rawget_value(globals, "jit")
  local jit_version = type_value(jit_table) == "table"
    and rawget_value(jit_table, "version") or nil
  local raw_version = rawget_value(globals, "_VERSION")
  local version, version_truncated = bounded_string(raw_version, 256)
  if not lua_type_name(type_value(raw_version)) then version_truncated = true end
  local implementation, implementation_truncated
  if type_value(jit_version) == "string" then
    implementation, implementation_truncated = bounded_string(jit_version, 256)
  else
    implementation = version
    implementation_truncated = version_truncated
  end
  local runtime = {
    version = version,
    version_type = lua_type_name(type_value(raw_version)) and type_value(raw_version) or nil,
    version_truncated = version_truncated or nil,
    implementation = implementation,
    implementation_truncated = implementation_truncated or nil,
  }

  local state = {
    schema_version = 1,
    observation = "cooperative-live",
    runtime = runtime,
    package = {},
    limitations = json_array({
      "Only public package-table fields are observed; the runtime registry may hold different tables.",
      "CWD, environment values and native loader state are not queried.",
      "Runtime and package strings are bounded; truncated fields are marked.",
      "Loaded and preloaded values are represented by type and truthiness only.",
      "Runtime-specific types outside the snapshot schema (such as cdata) are omitted and mark the affected list truncated.",
      "Registered adapter metadata is listed without invoking adapter callbacks.",
    }),
    adapters = adapter_listing(),
    limits = {
      entry_limit = limit,
      truncated = version_truncated or implementation_truncated,
    },
  }

  if type_value(package_table) ~= "table" then
    state.package.available = false
    return state
  end
  state.package.available = true
  local path = rawget_value(package_table, "path")
  local cpath = rawget_value(package_table, "cpath")
  local config = rawget_value(package_table, "config")
  state.package.path_type = type_value(path)
  state.package.cpath_type = type_value(cpath)
  state.package.config_type = type_value(config)
  local path_value, path_truncated = bounded_string(path, SNAPSHOT_STRING_LIMIT)
  local cpath_value, cpath_truncated = bounded_string(cpath, SNAPSHOT_STRING_LIMIT)
  local config_value, config_truncated = bounded_string(config, 4096)
  if path_value ~= nil then state.package.path = path_value end
  if cpath_value ~= nil then state.package.cpath = cpath_value end
  if config_value ~= nil then state.package.config = config_value end
  if path_truncated then state.package.path_truncated = true end
  if cpath_truncated then state.package.cpath_truncated = true end
  if config_truncated then state.package.config_truncated = true end

  local searcher_info = describe_searchers(
    package_table, limit, field_options(options, "include_debug_metadata") == true)
  state.package.searchers = searcher_info
  state.package.loaded, state.limits.loaded_truncated = collect_named(
    rawget_value(package_table, "loaded"), limit)
  state.package.preload, state.limits.preload_truncated = collect_named(
    rawget_value(package_table, "preload"), limit)
  state.limits.truncated = searcher_info.truncated
    or searcher_info.tail_scan_truncated
    or state.limits.loaded_truncated == true
    or state.limits.preload_truncated == true
    or path_truncated or cpath_truncated or config_truncated
    or version_truncated or implementation_truncated
  return state
end

local function pointer_component(value)
  return string_gsub(string_gsub(value, "~", "~0"), "/", "~1")
end

local function has_only_fields(value, allowed)
  if type_value(value) ~= "table" then return false end
  local key = next_value(value)
  while not rawequal_value(key, nil) do
    if type_value(key) ~= "string" or allowed[key] ~= true then return false end
    key = next_value(value, key)
  end
  return true
end

local function dense_array(value, item_check)
  if type_value(value) ~= "table" then return false end
  local count, maximum = 0, 0
  local key = next_value(value)
  while not rawequal_value(key, nil) do
    if type_value(key) ~= "number" or key < 1 or key > 100000
      or key ~= math_floor(key) then return false end
    count = count + 1
    if key > maximum then maximum = key end
    key = next_value(value, key)
  end
  if count ~= maximum then return false end
  if count == 0 and JSON_ARRAYS[value] ~= true then return false end
  for index = 1, count do
    if not item_check(rawget_value(value, index)) then return false end
  end
  return true
end

local function snapshot_envelope(value)
  return type_value(value) == "table"
    and (rawget_value(value, "schema_version") == 1
      or rawget_value(value, "schema_version") == 2)
    and rawget_value(value, "observation") == "cooperative-live"
    and type_value(rawget_value(value, "runtime")) == "table"
    and type_value(rawget_value(value, "package")) == "table"
end

local function valid_module_entry(item)
  return has_only_fields(item, { name = true, value_type = true, truthy = true })
    and type_value(rawget_value(item, "name")) == "string"
    and lua_type_name(rawget_value(item, "value_type"))
    and type_value(rawget_value(item, "truthy")) == "boolean"
end

local function valid_searcher_entry(item)
  if not has_only_fields(item, {
    index = true, value_type = true, is_hole = true, reachable = true,
    function_kind = true, source = true, source_truncated = true,
    definition_line = true,
  }) or type_value(rawget_value(item, "index")) ~= "number"
    or rawget_value(item, "index") < 1
    or rawget_value(item, "index") > 100001
    or rawget_value(item, "index") ~= math_floor(rawget_value(item, "index"))
    or type_value(rawget_value(item, "value_type")) ~= "string"
    or not lua_type_name(rawget_value(item, "value_type"))
    or type_value(rawget_value(item, "is_hole")) ~= "boolean"
    or type_value(rawget_value(item, "reachable")) ~= "boolean" then return false end
  local kind = rawget_value(item, "function_kind")
  if kind ~= nil and kind ~= "unknown" and kind ~= "Lua" and kind ~= "C" then return false end
  local source = rawget_value(item, "source")
  if source ~= nil and type_value(source) ~= "string" then return false end
  local source_truncated = rawget_value(item, "source_truncated")
  if source_truncated ~= nil and type_value(source_truncated) ~= "boolean" then return false end
  local line = rawget_value(item, "definition_line")
  return line == nil or type_value(line) == "number"
end

local function valid_searchers(value)
  if type_value(value) ~= "table" then return false end
  local length = rawget_value(value, "length")
  local terminated_at = rawget_value(value, "terminated_at")
  return has_only_fields(value, {
    field = true, entries = true, length = true, truncated = true,
    terminated_at = true, unreachable_entries = true, tail_scan_truncated = true,
  })
    and (rawget_value(value, "field") == "loaders"
      or rawget_value(value, "field") == "searchers")
    and dense_array(rawget_value(value, "entries"), valid_searcher_entry)
    and type_value(length) == "number" and length >= 0 and length <= 100000
    and length == math_floor(length)
    and type_value(rawget_value(value, "truncated")) == "boolean"
    and type_value(rawget_value(value, "unreachable_entries")) == "boolean"
    and type_value(rawget_value(value, "tail_scan_truncated")) == "boolean"
    and (terminated_at == nil or (type_value(terminated_at) == "number"
      and terminated_at >= 1 and terminated_at <= 100001
      and terminated_at == math_floor(terminated_at)))
end

local function valid_adapter_entry(value)
  if not has_only_fields(value, {
    id = true, api_version = true, label = true, operations = true,
    semantics = true, limitations = true,
  }) or type_value(rawget_value(value, "id")) ~= "string"
    or rawget_value(value, "api_version") ~= ADAPTER_API_VERSION
    or type_value(rawget_value(value, "label")) ~= "string" then return false end
  return dense_array(rawget_value(value, "operations"), function(operation)
    return type_value(operation) == "string"
      and (operation == "identify" or operation == "snapshot" or operation == "inspect"
        or operation == "enrich" or operation == "cache" or operation == "findings")
  end)
end

local function context_runtime_rule(runtime)
  local implementation = rawget_value(runtime, "implementation")
  if type_value(implementation) == "string"
    and string_sub(implementation, 1, 7) == "LuaJIT " then
    return "generic-only"
  end
  local version = rawget_value(runtime, "version")
  if version == "Lua 5.1" then return "generic-only" end
  if version == "Lua 5.2" or version == "Lua 5.3"
    or version == "Lua 5.4" or version == "Lua 5.5" then
    return "versioned-before-generic"
  end
  return "unknown"
end

local function context_path_rule(environment, rule, kind, runtime)
  local lower = kind == "lua" and "LUA_PATH" or "LUA_CPATH"
  local variables = rawget_value(environment, "variables")
  local states = {}
  if type_value(variables) == "table" then
    for index = 1, #variables do
      local item = rawget_value(variables, index)
      if type_value(item) == "table" then
        states[rawget_value(item, "name")] = rawget_value(item, "state")
      end
    end
  end
  local version = rawget_value(runtime, "version")
  local minor = type_value(version) == "string" and string_sub(version, -1) or nil
  local versioned = rule == "versioned-before-generic" and minor ~= nil
    and (kind == "lua" and "LUA_PATH_5_" or "LUA_CPATH_5_") .. minor or nil
  local generic_state = states[lower]
  local versioned_state = versioned ~= nil and states[versioned] or nil
  local candidate, complete
  if rule == "unknown" then
    candidate, complete = "unknown", false
  elseif rule == "generic-only" then
    if generic_state == "present" then candidate = "generic-variable"
    elseif generic_state == "truncated" or generic_state == "invalid-utf8" then
      candidate = "generic-variable"
    elseif generic_state == "absent" then candidate = "compiled-default"
    else candidate = "unknown" end
    complete = generic_state == "present" or generic_state == "absent"
  else
    if versioned_state == "present" then candidate = "versioned-variable"
    elseif versioned_state == "truncated" or versioned_state == "invalid-utf8" then
      candidate = "versioned-variable"
    elseif versioned_state ~= "absent" then candidate = "unknown"
    elseif generic_state == "present" then candidate = "generic-variable"
    elseif generic_state == "truncated" or generic_state == "invalid-utf8" then
      candidate = "generic-variable"
    elseif generic_state == "absent" then candidate = "compiled-default"
    else candidate = "unknown" end
    complete = (versioned_state == "present" or versioned_state == "absent")
      and (generic_state == "present" or generic_state == "absent")
  end
  return {
    generic_variable = lower,
    versioned_variable = versioned,
    startup_candidate = candidate,
    complete = complete,
  }
end

local function valid_snapshot_context(value, runtime)
  if not has_only_fields(value, {
    source = true, complete = true, working_directory = true,
    environment = true, limitations = true,
  }) or rawget_value(value, "source") ~= "caller-supplied"
    or type_value(rawget_value(value, "complete")) ~= "boolean"
    or not dense_array(rawget_value(value, "limitations"), function(item)
      return type_value(item) == "string" and #item <= 4096
    end) then return false end

  local cwd = rawget_value(value, "working_directory")
  if not has_only_fields(cwd, {
    state = true, source = true, verified = true, value = true, byte_length = true,
  }) or rawget_value(cwd, "source") ~= "caller-supplied"
    or rawget_value(cwd, "verified") ~= false then return false end
  local cwd_state = rawget_value(cwd, "state")
  local cwd_value = rawget_value(cwd, "value")
  local cwd_length = rawget_value(cwd, "byte_length")
  if cwd_state == "observed" then
    if type_value(cwd_value) ~= "string" or #cwd_value > SNAPSHOT_CWD_LIMIT
      or not valid_utf8(cwd_value) or cwd_length ~= nil then return false end
  elseif cwd_state == "unavailable" then
    if cwd_value ~= nil or cwd_length ~= nil then return false end
  elseif cwd_state == "invalid-utf8" or cwd_state == "truncated" then
    if cwd_value ~= nil or type_value(cwd_length) ~= "number"
      or cwd_length < 0 or cwd_length ~= math_floor(cwd_length) then return false end
    if cwd_state == "truncated" and cwd_length <= SNAPSHOT_CWD_LIMIT then return false end
    if cwd_state == "invalid-utf8" and cwd_length > SNAPSHOT_CWD_LIMIT then return false end
  else
    return false
  end

  local environment = rawget_value(value, "environment")
  if not has_only_fields(environment, {
    source = true, complete = true, variables = true, path_rules = true, truncated = true,
  }) or rawget_value(environment, "source") ~= "caller-supplied"
    or type_value(rawget_value(environment, "complete")) ~= "boolean"
    or type_value(rawget_value(environment, "truncated")) ~= "boolean"
    or not dense_array(rawget_value(environment, "variables"), function(item)
      if not has_only_fields(item, {
        name = true, state = true, value = true, byte_length = true,
      }) then return false end
      local name = rawget_value(item, "name")
      local state = rawget_value(item, "state")
      local item_value = rawget_value(item, "value")
      local length = rawget_value(item, "byte_length")
      if type_value(name) ~= "string"
        or SNAPSHOT_CONTEXT_ENVIRONMENT_NAMES[name] ~= true then return false end
      if state == "present" then
        return type_value(item_value) == "string"
          and #item_value <= SNAPSHOT_ENV_VALUE_LIMIT and valid_utf8(item_value)
          and length == nil
      elseif state == "absent" or state == "unknown" then
        return item_value == nil and length == nil
      elseif state == "invalid-utf8" or state == "truncated" then
        return item_value == nil and type_value(length) == "number"
          and length >= 0 and length == math_floor(length)
          and ((state == "truncated" and length > SNAPSHOT_ENV_VALUE_LIMIT)
            or (state == "invalid-utf8" and length <= SNAPSHOT_ENV_VALUE_LIMIT))
      end
      return false
    end) then return false end

  local variables = rawget_value(environment, "variables")
  if #variables ~= SNAPSHOT_CONTEXT_ENVIRONMENT_LIMIT then return false end
  local seen = {}
  for index = 1, #variables do
    local name = rawget_value(variables[index], "name")
    if seen[name] then return false end
    seen[name] = true
  end
  for _, name in ipairs_values(SNAPSHOT_CONTEXT_ENVIRONMENT_ORDER) do
    if not seen[name] then return false end
  end
  local context_truncated = false
  for index = 1, #variables do
    if rawget_value(variables[index], "state") == "truncated" then
      context_truncated = true
    end
  end
  if rawget_value(environment, "truncated") ~= context_truncated then return false end
  local rules = rawget_value(environment, "path_rules")
  local expected_rule = context_runtime_rule(runtime)
  if not has_only_fields(rules, { rule = true, lua = true, c = true })
    or rawget_value(rules, "rule") ~= expected_rule then return false end
  for _, key in ipairs_values({ "lua", "c" }) do
    local item = rawget_value(rules, key)
    if not has_only_fields(item, {
      generic_variable = true, versioned_variable = true,
      startup_candidate = true, complete = true,
    }) then return false end
    local expected = context_path_rule(environment, expected_rule, key, runtime)
    for _, field in ipairs_values({ "generic_variable", "versioned_variable",
      "startup_candidate", "complete" }) do
      if rawget_value(item, field) ~= expected[field] then return false end
    end
  end
  local env_complete = rawget_value(rules, "lua").complete
    and rawget_value(rules, "c").complete
  if rawget_value(environment, "complete") ~= env_complete then return false end
  return rawget_value(value, "complete") == (cwd_state == "observed" and env_complete)
end

local function valid_snapshot(value)
  if not snapshot_envelope(value) then return false end
  local schema_version = rawget_value(value, "schema_version")
  local root_fields = {
    schema_version = true, observation = true, runtime = true, package = true,
    limitations = true, adapters = true, limits = true,
  }
  if schema_version == 2 then
    root_fields.context = true
    root_fields.redacted = true
  end
  if not has_only_fields(value, root_fields) then return false end
  local runtime, package_info, limits = rawget_value(value, "runtime"),
    rawget_value(value, "package"), rawget_value(value, "limits")
  local runtime_fields = {
    version = true, version_type = true, version_truncated = true,
    implementation = true, implementation_truncated = true,
  }
  if not has_only_fields(runtime, runtime_fields)
    or not has_only_fields(package_info, {
      available = true, path_type = true, cpath_type = true, config_type = true,
      path = true, cpath = true, config = true, path_truncated = true,
      cpath_truncated = true, config_truncated = true, searchers = true,
      loaded = true, preload = true,
    })
    or not has_only_fields(limits, {
      entry_limit = true, truncated = true, loaded_truncated = true,
      preload_truncated = true, context_truncated = true,
    }) then return false end
  if schema_version == 2 then
    if not valid_snapshot_context(rawget_value(value, "context"), runtime)
      or type_value(rawget_value(limits, "context_truncated")) ~= "boolean" then return false end
    local context = rawget_value(value, "context")
    local context_cwd = rawget_value(context, "working_directory")
    local context_environment = rawget_value(context, "environment")
    local expected_context_truncated = rawget_value(context_cwd, "state") == "truncated"
      or rawget_value(context_environment, "truncated") == true
    if rawget_value(limits, "context_truncated") ~= expected_context_truncated
      or (expected_context_truncated and rawget_value(limits, "truncated") ~= true) then
      return false
    end
    local redacted = rawget_value(value, "redacted")
    if redacted ~= nil and redacted ~= true then return false end
  elseif rawget_value(limits, "context_truncated") ~= nil then
    return false
  end

  for _, key in ipairs_values({ "version", "implementation" }) do
    local item = rawget_value(runtime, key)
    if item ~= nil and type_value(item) ~= "string" then return false end
  end
  local version_type = rawget_value(runtime, "version_type")
  if version_type ~= nil and (type_value(version_type) ~= "string"
    or not lua_type_name(version_type)) then return false end
  for _, key in ipairs_values({ "version_truncated", "implementation_truncated" }) do
    local item = rawget_value(runtime, key)
    if item ~= nil and type_value(item) ~= "boolean" then return false end
  end
  if type_value(rawget_value(package_info, "available")) ~= "boolean"
    or type_value(rawget_value(limits, "entry_limit")) ~= "number"
    or type_value(rawget_value(limits, "truncated")) ~= "boolean"
    or rawget_value(limits, "entry_limit") < 1
    or rawget_value(limits, "entry_limit") > 100000
    or not dense_array(rawget_value(value, "limitations"), function(item)
      return type_value(item) == "string"
    end)
    or not dense_array(rawget_value(value, "adapters"), valid_adapter_entry) then return false end
  for _, key in ipairs_values({ "loaded_truncated", "preload_truncated" }) do
    local item = rawget_value(limits, key)
    if item ~= nil and type_value(item) ~= "boolean" then return false end
  end
  local context_truncated = rawget_value(limits, "context_truncated")
  if context_truncated ~= nil and type_value(context_truncated) ~= "boolean" then
    return false
  end

  if rawget_value(package_info, "available") == false then
    return next_value(package_info, "available") == nil
  end
  for _, key in ipairs_values({ "path_type", "cpath_type", "config_type" }) do
    if type_value(rawget_value(package_info, key)) ~= "string" then return false end
  end
  for _, key in ipairs_values({ "path", "cpath", "config" }) do
    local item = rawget_value(package_info, key)
    if item ~= nil and type_value(item) ~= "string" then return false end
  end
  for _, key in ipairs_values({ "path_truncated", "cpath_truncated", "config_truncated" }) do
    local item = rawget_value(package_info, key)
    if item ~= nil and type_value(item) ~= "boolean" then return false end
  end
  local searchers = rawget_value(package_info, "searchers")
  if not valid_searchers(searchers)
    or not dense_array(rawget_value(package_info, "loaded"), valid_module_entry)
    or not dense_array(rawget_value(package_info, "preload"), valid_module_entry) then return false end
  return true
end

function M.encode_snapshot(snapshot, options)
  if not valid_snapshot(snapshot) then
    return nil, "input must be a schema v1 or v2 cooperative-live snapshot"
  end
  return M.encode_json(snapshot, options)
end

function M.decode_snapshot(text, options)
  local snapshot, err = M.decode_json(text, options)
  if snapshot == nil then return nil, err end
  if not valid_snapshot(snapshot) then
    return nil, "input must be a schema v1 or v2 cooperative-live snapshot"
  end
  return snapshot
end

function M.snapshot_json(options)
  return M.encode_snapshot(M.snapshot(options), options)
end

local function make_context_snapshot(snapshot, context)
  if context ~= nil and type_value(context) ~= "table" then
    return nil, "context must be a table"
  end
  if context ~= nil and not has_only_fields(context, { cwd = true, environment = true }) then
    return nil, "context contains an unsupported field"
  end
  local cwd_input
  if context ~= nil then cwd_input = rawget_value(context, "cwd") end
  local cwd = { source = "caller-supplied", verified = false }
  if cwd_input == nil then
    cwd.state = "unavailable"
  elseif type_value(cwd_input) ~= "string" then
    return nil, "context.cwd must be a string or omitted"
  elseif #cwd_input > SNAPSHOT_CWD_LIMIT then
    cwd.state = "truncated"
    cwd.byte_length = #cwd_input
  elseif not valid_utf8(cwd_input) then
    cwd.state = "invalid-utf8"
    cwd.byte_length = #cwd_input
  else
    cwd.state = "observed"
    cwd.value = cwd_input
  end

  local environment_input
  if context ~= nil then environment_input = rawget_value(context, "environment") end
  if environment_input ~= nil and type_value(environment_input) ~= "table" then
    return nil, "context.environment must be a table or omitted"
  end
  if environment_input ~= nil
    and not has_only_fields(environment_input, SNAPSHOT_CONTEXT_ENVIRONMENT_NAMES) then
    return nil, "context.environment contains an unsupported variable"
  end
  local variables, environment_truncated = json_array(), false
  for _, name in ipairs_values(SNAPSHOT_CONTEXT_ENVIRONMENT_ORDER) do
    local item = { name = name }
    local value
    if environment_input ~= nil then value = rawget_value(environment_input, name) end
    if value == false then
      item.state = "absent"
    elseif value == nil then
      item.state = "unknown"
    elseif type_value(value) ~= "string" then
      return nil, "context environment values must be strings or false"
    elseif #value > SNAPSHOT_ENV_VALUE_LIMIT then
      item.state = "truncated"
      item.byte_length = #value
      environment_truncated = true
    elseif not valid_utf8(value) then
      item.state = "invalid-utf8"
      item.byte_length = #value
    else
      item.state = "present"
      item.value = value
    end
    variables[#variables + 1] = item
  end
  local environment = {
    source = "caller-supplied",
    complete = false,
    variables = variables,
    truncated = environment_truncated,
  }
  local rule = context_runtime_rule(snapshot.runtime)
  local temporary = { variables = variables }
  local path_rules = {
    rule = rule,
    lua = context_path_rule(temporary, rule, "lua", snapshot.runtime),
    c = context_path_rule(temporary, rule, "c", snapshot.runtime),
  }
  environment.path_rules = path_rules
  environment.complete = path_rules.lua.complete and path_rules.c.complete
  local context_complete = cwd.state == "observed" and environment.complete
  local truncated = cwd.state == "truncated" or environment_truncated
  local state = snapshot
  state.schema_version = 2
  state.context = {
    source = "caller-supplied",
    complete = context_complete,
    working_directory = cwd,
    environment = environment,
    limitations = json_array({
      "Context values are caller-supplied and are not verified against the process.",
      "The working directory and environment are not queried by Require Lens.",
      "Path-variable precedence describes startup configuration, not later mutations.",
      "Environment values outside Lua module path variables are not collected.",
    }),
  }
  state.limits.context_truncated = truncated
  state.limits.truncated = state.limits.truncated or truncated
  state.limitations[2] = "CWD and environment values are not queried; optional context is caller-supplied."
  state.limitations[#state.limitations + 1] =
    "Caller-supplied context is unverified and may be stale or incomplete."
  return state
end

function M.snapshot_context(context, options)
  local snapshot, err = make_context_snapshot(M.snapshot(options), context)
  if snapshot == nil then return nil, err end
  return snapshot
end

function M.snapshot_context_json(context, options)
  local snapshot, err = M.snapshot_context(context, options)
  if snapshot == nil then return nil, err end
  return M.encode_snapshot(snapshot, options)
end

local function literal_replace(value, needle, replacement)
  local pieces, offset, found_any = {}, 1, false
  while true do
    local first, last = string_find(value, needle, offset, true)
    if first == nil then break end
    found_any = true
    pieces[#pieces + 1] = string_sub(value, offset, first - 1)
    pieces[#pieces + 1] = replacement
    offset = last + 1
  end
  if not found_any then return value end
  pieces[#pieces + 1] = string_sub(value, offset)
  return table_concat(pieces)
end

function M.redact_snapshot(snapshot, options)
  if not valid_snapshot(snapshot) or rawget_value(snapshot, "schema_version") ~= 2 then
    return nil, "redaction requires a valid schema v2 cooperative-live snapshot"
  end
  local prefixes = field_options(options, "path_prefixes")
  local prefix_values, seen_prefixes = {}, {}
  local function absolute_prefix(value)
    local first, second, third = string_byte(value, 1), string_byte(value, 2),
      string_byte(value, 3)
    return first == 47 or (first == 92 and second == 92)
      or ((first >= 65 and first <= 90 or first >= 97 and first <= 122)
        and second == 58 and (third == 47 or third == 92))
  end
  if prefixes ~= nil then
    if type_value(prefixes) ~= "table" then
      return nil, "path_prefixes must be an array"
    end
    local count, maximum = 0, 0
    local key, value = next_value(prefixes)
    while not rawequal_value(key, nil) do
      if type_value(key) ~= "number" or key < 1 or key > 32
        or key ~= math_floor(key) then return nil, "path_prefixes must be a dense array" end
      count = count + 1
      if key > maximum then maximum = key end
      if type_value(value) ~= "string" or #value == 0 or #value > 4096
        or not valid_utf8(value) then return nil, "path prefixes must be nonempty UTF-8 strings" end
      if not absolute_prefix(value) then
        return nil, "path prefixes must be absolute filesystem paths"
      end
      if not seen_prefixes[value] then
        seen_prefixes[value] = true
        prefix_values[#prefix_values + 1] = value
      end
      key, value = next_value(prefixes, key)
    end
    if count ~= maximum then return nil, "path_prefixes must be a dense array" end
  end
  sort(prefix_values, function(a, b)
    if #a == #b then return bytewise_less(a, b) end
    return #a > #b
  end)
  local path_tokens = {}
  for index, prefix in ipairs_values(prefix_values) do
    path_tokens[#path_tokens + 1] = { value = prefix, token = "<redacted-path-" .. index .. ">" }
  end

  local limits = json_limits(options)
  local copied, copy_error = json_copy(snapshot, {
    seen = {}, nodes = 0, node_limit = limits.node_limit,
    depth_limit = limits.depth_limit, entries = 0, entry_limit = limits.entry_limit,
    index_limit = limits.index_limit, bytes = 0, byte_limit = limits.byte_limit,
    string_limit = limits.string_limit,
  }, 0)
  if copy_error ~= nil then return nil, copy_error end

  local module_names, seen_names = {}, {}
  local package_info = rawget_value(copied, "package")
  for _, field in ipairs_values({ "loaded", "preload" }) do
    local entries = rawget_value(package_info, field)
    if type_value(entries) == "table" then
      for index = 1, #entries do
        local entry = rawget_value(entries, index)
        local name = type_value(entry) == "table" and rawget_value(entry, "name") or nil
        if type_value(name) == "string" and not seen_names[name] then
          seen_names[name] = true
          module_names[#module_names + 1] = name
        end
      end
    end
  end
  sort(module_names, function(a, b)
    if #a == #b then return bytewise_less(a, b) end
    return #a > #b
  end)
  local module_tokens = {}
  for index, name in ipairs_values(module_names) do
    module_tokens[name] = "<module-" .. index .. ">"
  end

  local function redact_string(value)
    for _, item in ipairs_values(path_tokens) do
      value = literal_replace(value, item.value, item.token)
    end
    return value
  end

  local copied_limitations = rawget_value(copied, "limitations")
  copied_limitations[#copied_limitations + 1] =
    "Automatic redaction cannot guarantee removal of every secret in arbitrary diagnostic text."
  local state = { seen = {}, nodes = 0, entries = 0 }
  local function transform(value, depth, scope)
    if rawequal_value(value, JSON_NULL) then return JSON_NULL end
    local kind = type_value(value)
    if kind == "string" then
      if scope == "module-entry" and module_tokens[value] ~= nil then
        return module_tokens[value]
      end
      return redact_string(value)
    end
    if kind ~= "table" then return value end
    if depth >= limits.depth_limit then return nil, "redaction nesting limit exceeded" end
    state.nodes = state.nodes + 1
    if state.nodes > limits.node_limit then return nil, "redaction node limit exceeded" end
    if state.seen[value] then return nil, "cyclic snapshot data" end
    state.seen[value] = true
    local output = JSON_ARRAYS[value] == true and json_array() or {}
    local key, child = next_value(value)
    while not rawequal_value(key, nil) do
      state.entries = state.entries + 1
      if state.entries > limits.entry_limit then
        state.seen[value] = nil
        return nil, "redaction entry limit exceeded"
      end
      local new_key = type_value(key) == "string" and redact_string(key) or key
      if rawget_value(output, new_key) ~= nil then
        state.seen[value] = nil
        return nil, "redaction produced duplicate object keys"
      end
      local child_scope
      if scope == nil and key == "package" then child_scope = "package"
      elseif scope == "package" and (key == "loaded" or key == "preload") then
        child_scope = "module-array"
      elseif scope == "module-array" and type_value(key) == "number" then
        child_scope = "module-entry"
      elseif scope == "module-entry" then
        child_scope = key == "name" and "module-entry" or nil
      end
      local new_value, err = transform(child, depth + 1, child_scope)
      if err ~= nil then
        state.seen[value] = nil
        return nil, err
      end
      rawset_value(output, new_key, new_value)
      key, child = next_value(value, key)
    end
    state.seen[value] = nil
    return output
  end
  local redacted, err = transform(copied, 0)
  if err ~= nil then return nil, err end
  redacted.redacted = true
  local _, validation_error = M.encode_snapshot(redacted, options)
  if validation_error ~= nil then return nil, validation_error end
  return redacted
end

local function bounded_array_length(value, limit)
  if type_value(value) ~= "table" then return 0, true end
  for index = 1, limit do
    if rawget_value(value, index) == nil then
      local key, scanned = next_value(value), 0
      while not rawequal_value(key, nil) and scanned < limit do
        scanned = scanned + 1
        if type_value(key) ~= "number" or key < 1 or key >= index
          or key ~= math_floor(key) then
          return index - 1, true
        end
        key = next_value(value, key)
      end
      return index - 1, not rawequal_value(key, nil)
    end
  end
  local key, scanned = next_value(value), 0
  while not rawequal_value(key, nil) and scanned < limit do
    scanned = scanned + 1
    if type_value(key) ~= "number" or key < 1 or key > limit
      or key ~= math_floor(key) then
      return limit, true
    end
    key = next_value(value, key)
  end
  return limit, not rawequal_value(key, nil)
end

function M.compare_snapshots(left, right, options)
  if not snapshot_envelope(left) or not snapshot_envelope(right) then
    return nil, "both inputs must be supported cooperative-live snapshots"
  end
  if rawget_value(left, "schema_version") ~= rawget_value(right, "schema_version") then
    return nil, "snapshot schema versions must match"
  end

  local entry_limit = bounded_integer(field_options(options, "entry_limit"), 4096, 100000)
  local change_limit = bounded_integer(field_options(options, "change_limit"), 4096, 100000)
  local include_values = field_options(options, "include_values") == true
  local report = {
    schema_version = 1,
    operation = "compare-snapshots",
    outcome = "identical",
    left_runtime = nil,
    right_runtime = nil,
    changes = json_array(),
    truncated = false,
    values_included = include_values,
    limits = { entry_limit = entry_limit, change_limit = change_limit },
  }
  local left_runtime = rawget_value(rawget_value(left, "runtime"), "implementation")
  local right_runtime = rawget_value(rawget_value(right, "runtime"), "implementation")
  if type_value(left_runtime) == "string" then
    report.left_runtime = string_sub(left_runtime, 1, 256)
  end
  if type_value(right_runtime) == "string" then
    report.right_runtime = string_sub(right_runtime, 1, 256)
  end
  local left_limits = rawget_value(left, "limits")
  local right_limits = rawget_value(right, "limits")
  report.truncated = (type_value(left_limits) == "table"
      and rawget_value(left_limits, "truncated") == true)
    or (type_value(right_limits) == "table"
      and rawget_value(right_limits, "truncated") == true)
  local snapshot_version = rawget_value(left, "schema_version")
  if snapshot_version == 2 then
    local left_context = rawget_value(left, "context")
    local right_context = rawget_value(right, "context")
    if type_value(left_context) ~= "table" or type_value(right_context) ~= "table" then
      report.truncated = true
    else
      report.truncated = report.truncated
        or rawget_value(left_context, "complete") ~= true
        or rawget_value(right_context, "complete") ~= true
      local left_environment = rawget_value(left_context, "environment")
      local right_environment = rawget_value(right_context, "environment")
      report.truncated = report.truncated
        or type_value(left_environment) ~= "table"
        or type_value(right_environment) ~= "table"
        or rawget_value(left_environment, "complete") ~= true
        or rawget_value(right_environment, "complete") ~= true
    end
  end

  local function add(path, before, after)
    if before == after then return end
    if #report.changes >= change_limit then
      report.truncated = true
      return
    end
    local before_type, after_type = type_value(before), type_value(after)
    local item = {
      path = path,
      state = before == nil and "added" or (after == nil and "removed" or "changed"),
      before_type = before_type,
      after_type = after_type,
    }
    local function copy_side(prefix, value, value_type)
      if value_type == "string" then
        item[prefix .. "_length"] = #value
        if include_values then
          item[prefix] = string_sub(value, 1, SNAPSHOT_DIFF_STRING_LIMIT)
          if #value > SNAPSHOT_DIFF_STRING_LIMIT then item[prefix .. "_truncated"] = true end
        end
      elseif value_type == "boolean" or value_type == "number" then
        item[prefix] = value
      end
    end
    if before ~= nil then copy_side("before", before, before_type) end
    if after ~= nil then copy_side("after", after, after_type) end
    report.changes[#report.changes + 1] = item
  end

  local function compare_fields(path, before, after, fields)
    if type_value(before) ~= "table" or type_value(after) ~= "table" then
      report.truncated = true
      return
    end
    for _, field in ipairs_values(fields) do
      add(path .. "/" .. pointer_component(field),
        rawget_value(before, field), rawget_value(after, field))
    end
  end

  compare_fields("/runtime", rawget_value(left, "runtime"),
    rawget_value(right, "runtime"), {
      "version", "version_type", "version_truncated", "implementation",
      "implementation_truncated",
    })

  if snapshot_version == 2 then
    local left_context = rawget_value(left, "context")
    local right_context = rawget_value(right, "context")
    compare_fields("/context", left_context, right_context, { "source", "complete" })
    local left_cwd = type_value(left_context) == "table"
      and rawget_value(left_context, "working_directory") or nil
    local right_cwd = type_value(right_context) == "table"
      and rawget_value(right_context, "working_directory") or nil
    compare_fields("/context/working_directory", left_cwd, right_cwd,
      { "state", "source", "verified", "value", "byte_length" })
    local left_environment = type_value(left_context) == "table"
      and rawget_value(left_context, "environment") or nil
    local right_environment = type_value(right_context) == "table"
      and rawget_value(right_context, "environment") or nil
    compare_fields("/context/environment", left_environment, right_environment,
      { "source", "complete", "truncated" })
    if type_value(left_environment) == "table" and type_value(right_environment) == "table" then
      local left_rules = rawget_value(left_environment, "path_rules")
      local right_rules = rawget_value(right_environment, "path_rules")
      compare_fields("/context/environment/path_rules", left_rules, right_rules, { "rule" })
      for _, kind in ipairs_values({ "lua", "c" }) do
        compare_fields("/context/environment/path_rules/" .. kind,
          type_value(left_rules) == "table" and rawget_value(left_rules, kind) or nil,
          type_value(right_rules) == "table" and rawget_value(right_rules, kind) or nil,
          { "generic_variable", "versioned_variable", "startup_candidate", "complete" })
      end
      local function variable_map(environment)
        local entries = rawget_value(environment, "variables")
        local count, was_truncated = bounded_array_length(entries, entry_limit)
        local map = {}
        for index = 1, count do
          local item = rawget_value(entries, index)
          local name = type_value(item) == "table" and rawget_value(item, "name") or nil
          if type_value(name) ~= "string" or map[name] ~= nil then
            was_truncated = true
            break
          end
          map[name] = item
        end
        return map, was_truncated
      end
      local before_map, before_truncated = variable_map(left_environment)
      local after_map, after_truncated = variable_map(right_environment)
      report.truncated = report.truncated or before_truncated or after_truncated
      local names, seen = {}, {}
      for name in next_value, before_map do names[#names + 1] = name; seen[name] = true end
      for name in next_value, after_map do
        if not seen[name] then names[#names + 1] = name end
      end
      sort(names, bytewise_less)
      for _, name in ipairs_values(names) do
        local before, after = before_map[name], after_map[name]
        local path = "/context/environment/variables/" .. pointer_component(name)
        compare_fields(path, before, after, { "state", "value", "byte_length" })
      end
    elseif left_environment ~= right_environment then
      report.truncated = true
    end
  end

  local left_package = rawget_value(left, "package")
  local right_package = rawget_value(right, "package")
  local left_available = rawget_value(left_package, "available")
  local right_available = rawget_value(right_package, "available")
  compare_fields("/package", left_package, right_package, { "available" })
  if type_value(left_available) ~= "boolean" or type_value(right_available) ~= "boolean"
    or left_available ~= right_available then
    report.truncated = true
  elseif left_available then
    compare_fields("/package", left_package, right_package, {
      "path", "path_type", "path_truncated", "cpath", "cpath_type",
      "cpath_truncated", "config", "config_type", "config_truncated",
    })
    local left_searchers = rawget_value(left_package, "searchers")
    local right_searchers = rawget_value(right_package, "searchers")
    compare_fields("/package/searchers", left_searchers, right_searchers, {
      "field", "length", "truncated", "terminated_at", "unreachable_entries",
      "tail_scan_truncated",
    })
    local left_searcher_entries = type_value(left_searchers) == "table"
      and rawget_value(left_searchers, "entries") or nil
    local right_searcher_entries = type_value(right_searchers) == "table"
      and rawget_value(right_searchers, "entries") or nil
    local left_searcher_count, left_searchers_truncated = bounded_array_length(
      left_searcher_entries, entry_limit)
    local right_searcher_count, right_searchers_truncated = bounded_array_length(
      right_searcher_entries, entry_limit)
    report.truncated = report.truncated or left_searchers_truncated
      or right_searchers_truncated
    local searcher_count = math_max(left_searcher_count, right_searcher_count)
    local searcher_fields = {
      "index", "value_type", "is_hole", "reachable", "function_kind", "source",
      "source_truncated", "definition_line",
    }
    for index = 1, searcher_count do
      local before = rawget_value(left_searcher_entries, index)
      local after = rawget_value(right_searcher_entries, index)
      local path = "/package/searchers/entries/" .. tostring_value(index - 1)
      if type_value(before) == "table" and type_value(after) == "table" then
        compare_fields(path, before, after, searcher_fields)
      else
        local before_type = type_value(before) == "table"
          and rawget_value(before, "value_type") or nil
        local after_type = type_value(after) == "table"
          and rawget_value(after, "value_type") or nil
        add(path .. "/value_type", before_type, after_type)
      end
    end

    local function named_map(entries)
      local map, bytes = {}, 0
      local count, was_truncated = bounded_array_length(entries, entry_limit)
      for index = 1, count do
        local entry = rawget_value(entries, index)
        local name = type_value(entry) == "table" and rawget_value(entry, "name") or nil
        if type_value(name) ~= "string" or #name > SNAPSHOT_NAME_LIMIT
          or bytes + #name > SNAPSHOT_NAME_BYTES or map[name] ~= nil then
          was_truncated = true
          break
        end
        bytes = bytes + #name
        map[name] = entry
      end
      return map, was_truncated
    end

    local function compare_named(label)
      local before_map, before_truncated = named_map(rawget_value(left_package, label))
      local after_map, after_truncated = named_map(rawget_value(right_package, label))
      report.truncated = report.truncated or before_truncated or after_truncated
      local names, seen = {}, {}
      for name in next_value, before_map do
        names[#names + 1] = name
        seen[name] = true
      end
      for name in next_value, after_map do
        if not seen[name] then names[#names + 1] = name end
      end
      sort(names, bytewise_less)
      for _, name in ipairs_values(names) do
        local before = before_map[name]
        local after = after_map[name]
        local path = "/package/" .. label .. "/" .. pointer_component(name)
        if before == nil or after == nil then
          local item = {
            path = path,
            state = before == nil and "added" or "removed",
          }
          local entry = before or after
          item.value_type = rawget_value(entry, "value_type")
          item.truthy = rawget_value(entry, "truthy")
          if #report.changes >= change_limit then
            report.truncated = true
            break
          end
          report.changes[#report.changes + 1] = item
        else
          compare_fields(path, before, after, { "value_type", "truthy" })
        end
      end
    end
    compare_named("loaded")
    compare_named("preload")
  end

  report.outcome = report.truncated and "incomplete"
    or (#report.changes == 0 and "identical" or "different")
  report.limits.truncated = report.truncated
  return report
end

function M.compare_snapshot_json(left_json, right_json, options)
  local left, left_error = M.decode_snapshot(left_json, options)
  if left == nil then return nil, "left snapshot: " .. tostring_value(left_error) end
  local right, right_error = M.decode_snapshot(right_json, options)
  if right == nil then return nil, "right snapshot: " .. tostring_value(right_error) end
  return M.compare_snapshots(left, right, options)
end

function M.describe_searchers(options)
  return M.snapshot(options).package.searchers
end

local function message_text(value, options)
  if field_options(options, "include_messages") ~= true or type_value(value) ~= "string" then
    return nil, false, false
  end
  local limit = bounded_integer(field_options(options, "message_limit"), 512, 4096)
  return observed_string(value, limit)
end

local function add_message(fields, field, value, options)
  local message, invalid_utf8, truncated = message_text(value, options)
  if message ~= nil then fields[field] = message end
  if invalid_utf8 then fields[field .. "_invalid_utf8"] = true end
  if truncated then fields[field .. "_truncated"] = true end
end

local function valid_probe_name(name, options)
  if type_value(name) ~= "string" then return nil, "module name must be a string" end
  local limit = bounded_integer(field_options(options, "name_limit"), 4096, 65536)
  if #name > limit then return nil, "module name exceeds the diagnostic limit" end
  if not valid_utf8(name) then return nil, "module name is not valid UTF-8" end
  return true
end

local function entry_evidence(t, name)
  local field_type = type_value(t)
  if field_type ~= "table" then return { table_type = field_type } end
  local value = rawget_value(t, name)
  return { table_type = field_type, value_type = type_value(value),
    present = not rawequal_value(value, nil), truthy = not not value }
end

function M.inspect(name, options)
  local ok, err = valid_probe_name(name, options)
  if not ok then return nil, err end
  local pkg = rawget_value(globals, "package")
  if type_value(pkg) ~= "table" then return nil, "package table is unavailable" end
  local loaded, preload = rawget_value(pkg, "loaded"), rawget_value(pkg, "preload")
  local report = {
    schema_version = 1, operation = "inspect-module", observation = "cooperative-live",
    module = name, loaded = entry_evidence(loaded, name), preload = entry_evidence(preload, name),
    registry = { status = "not-requested" },
  }
  if field_options(options, "include_registry") ~= true then return report end
  report.registry.status = "unavailable"
  if type_value(debug_getregistry) ~= "function" then return report end
  local observed, registry = protected_call(debug_getregistry)
  if not observed or type_value(registry) ~= "table" then return report end
  local reg = report.registry
  reg.status = "observed"
  for _, pair in ipairs_values({ { "loaded", "_LOADED" }, { "preload", "_PRELOAD" } }) do
    local value = rawget_value(registry, pair[2])
    local evidence = entry_evidence(value, name)
    reg[pair[1]] = evidence
    if type_value(value) == "table" then
      evidence.same_public_table = rawequal_value(value, rawget_value(pkg, pair[1]))
    end
  end
  return report
end

function M.probe_searchers(name, options)
  local ok, err = valid_probe_name(name, options)
  if not ok then return nil, err end
  if string_find(name, "\0", 1, true) then return nil, "module name contains a NUL byte" end

  local package_table = rawget_value(globals, "package")
  if type_value(package_table) ~= "table" then
    return nil, "package table is unavailable"
  end
  local field = package_field()
  local searchers = rawget_value(package_table, field)
  if type_value(searchers) ~= "table" then
    return nil, "package." .. field .. " is not a table"
  end
  local limit = bounded_integer(field_options(options, "searcher_limit"), 256, 4096)
  local length, _, terminator = sequence_length(searchers, limit)
  local unreachable, tail_scan_truncated = false, false
  if terminator ~= nil then
    unreachable, tail_scan_truncated = has_searchers_after(searchers, terminator, limit)
  end
  local runtime_raw = rawget_value(globals, "_VERSION")
  local runtime_value_type = type_value(runtime_raw)
  local runtime_version = runtime_value_type == "string" and runtime_raw or nil
  local runtime_invalid_utf8, runtime_truncated = false, false
  if runtime_version ~= nil then
    runtime_version, runtime_invalid_utf8, runtime_truncated = observed_string(runtime_version, 256)
  end
  local loaded = rawget_value(package_table, "loaded")
  local loaded_value
  if type_value(loaded) == "table" then loaded_value = rawget_value(loaded, name) end
  local report = {
    schema_version = 1,
    operation = "probe-searchers",
    runtime = runtime_version,
    runtime_value_type = runtime_value_type,
    runtime_invalid_utf8 = runtime_invalid_utf8,
    runtime_truncated = runtime_truncated,
    searchers_field = field,
    searchers_available = length,
    searcher_termination = terminator,
    unreachable_searchers = unreachable,
    tail_scan_truncated = tail_scan_truncated,
    module = name,
    searchers = json_array(),
    limitations = json_array({
      "Invokes searchers in the public package table; custom code may have arbitrary side effects.",
      "Does not invoke the returned loader or establish that the module will load.",
      "Does not inspect runtime registry tables or custom require implementations.",
    }),
  }
  if loaded_value then
    report.outcome = "already-loaded"
    report.loaded_value_type = type_value(loaded_value)
    return report
  end

  for index = 1, limit + 1 do
    local searcher = rawget_value(searchers, index)
    if rawequal_value(searcher, nil) then
      report.stopped_at = index
      report.outcome = "not-found"
      return report
    elseif index > limit then
      report.stopped_at = index
      report.searchers_truncated = true
      report.outcome = "uncertain"
      return report
    end
    local results = pack(protected_call(searcher, name))
    if not results[1] then
      local entry = { index = index, outcome = "error", error_type = type_value(results[2]) }
      add_message(entry, "error_message", results[2], options)
      report.searchers[#report.searchers + 1] = entry
      report.outcome = "searcher-error"
      report.error = entry
      return report
    end
    local returned = results[2]
    local returned_type = type_value(returned)
    local entry = {
      index = index,
      return_count = results.n - 1,
      return_type = returned_type,
    }
    if returned_type == "function" then
      entry.outcome = "loader"
      if results.n >= 3 then entry.loader_data_type = type_value(results[3]) end
      report.searchers[#report.searchers + 1] = entry
      report.outcome = "loader-selected"
      report.selected_searcher = index
      return report
    elseif returned_type == "string" or returned_type == "number" then
      entry.outcome = "miss"
      add_message(entry, "message", returned, options)
    else
      entry.outcome = "no-loader"
    end
    report.searchers[#report.searchers + 1] = entry
  end
end

local active_trace
local TRACE_STRING_LIMIT = 4096

local function trace_clock()
  if type_value(os_clock) ~= "function" then return nil end
  local ok, value = protected_call(os_clock)
  if not ok or type_value(value) ~= "number" or value ~= value
    or value == math_huge or value == -math_huge then
    return nil
  end
  return value
end

local function trace_duration(trace, started)
  if started == nil then
    return { duration_available = false, duration_clock = "unavailable" }
  end
  local finished = trace_clock()
  if finished == nil or finished < started then
    return { duration_available = false, duration_clock = "unavailable" }
  end
  return {
    duration_available = true,
    duration_clock = "process-cpu",
    duration_seconds = finished - started,
  }
end

local function return_description(results, offset)
  local first = results[offset]
  local value_type = type_value(first)
  if first == nil then return "nil", value_type end
  if value_type == "string" or value_type == "number" then return "miss", value_type end
  if value_type == "function" then return "loader", value_type end
  return "other", value_type
end

local function trace_thread()
  return (coroutine_running and coroutine_running()) or false
end

local function describe_tuple(fields, key, ...)
  local n = pack_select("#", ...)
  fields[key .. "_count"] = n
  local types = {}
  for i = 1, math_min(n, 16) do types[i] = type_value((pack_select(i, ...))) end
  fields[key .. "_types"] = table_concat(types, ",")
  if n > 16 then fields[key .. "_types_truncated"] = true end
end

local function describe_results(fields, key, result)
  local n = result.n - 1
  fields[key .. "_count"] = n
  local types = {}
  for i = 1, math_min(n, 16) do types[i] = type_value(result[i + 1]) end
  fields[key .. "_types"] = table_concat(types, ",")
  if n > 16 then fields[key .. "_types_truncated"] = true end
end

local function describe_callback(fields, callback, trace)
  if not trace.debug_metadata then return end
  for key, value in next_value, function_description(callback, true) do fields[key] = value end
end

local function event(trace, kind, fields)
  if not trace.active then return end
  if trace.byte_limit_hit or #trace.events >= trace.event_limit then
    trace.truncated = true
    return
  end
  local item = { sequence = #trace.events + 1, kind = kind, depth = trace.depths[trace_thread()] or 0 }
  for key, value in next_value, fields or {} do
    local value_type = type_value(value)
    if value_type == "string" then
      local prefix, invalid, truncated = observed_string(value, TRACE_STRING_LIMIT)
      item[key] = prefix
      if invalid then item[key .. "_invalid_utf8"] = true end
      if truncated then item[key .. "_truncated"] = true end
    elseif value_type == "number" or value_type == "boolean" then
      item[key] = value
    end
  end
  local size = 96
  for key, value in next_value, item do
    size = size + #key + (type_value(value) == "string" and #value or 16)
  end
  if trace.bytes + size > trace.byte_limit then
    trace.truncated = true
    trace.byte_limit_hit = true
    return
  end
  trace.bytes = trace.bytes + size
  trace.events[#trace.events + 1] = item
end

local function wrap_loader(trace, loader, index, module_name)
  local wrapper
  wrapper = function(...)
    if not trace.active or trace.byte_limit_hit then return loader(...) end
    local thread = trace_thread()
    local depth = trace.depths[thread] or 0
    if depth >= trace.depth_limit then
      trace.truncated = true
      return loader(...)
    end
    local start_fields = { searcher = index, module = module_name }
    describe_tuple(start_fields, "argument", ...)
    describe_callback(start_fields, loader, trace)
    event(trace, "loader-start", start_fields)
    local started = trace_clock()
    trace.depths[thread] = depth + 1
    local result = pack(protected_call(loader, ...))
    trace.depths[thread] = depth
    if not result[1] then
      local fields = {
        searcher = index,
        module = module_name,
        error_type = type_value(result[2]),
      }
      for key, value in next_value, trace_duration(trace, started) do
        fields[key] = value
      end
      add_message(fields, "error_message", result[2], trace.options)
      event(trace, "loader-error", fields)
      raise(result[2], 0)
    end
    local fields = {
      searcher = index, module = module_name,
      result_count = result.n - 1, result_type = type_value(result[2]),
    }
    for key, value in next_value, trace_duration(trace, started) do
      fields[key] = value
    end
    describe_results(fields, "result", result)
    event(trace, "loader-finish", fields)
    return unpack_values(result, 2, result.n)
  end
  return wrapper
end

local function wrap_searcher(trace, searcher, index, load_trace)
  local wrapper
  wrapper = function(...)
    if not trace.active or trace.byte_limit_hit then return searcher(...) end
    local thread = trace_thread()
    local depth = trace.depths[thread] or 0
    if depth >= trace.depth_limit then
      trace.truncated = true
      return searcher(...)
    end
    local first_argument = ...
    local module_name = type_value(first_argument) == "string" and first_argument or nil
    local start_fields = { searcher = index, module = module_name }
    describe_tuple(start_fields, "argument", ...)
    describe_callback(start_fields, searcher, trace)
    event(trace, "searcher-start", start_fields)
    local started = trace_clock()
    trace.depths[thread] = depth + 1
    local result = pack(protected_call(searcher, ...))
    trace.depths[thread] = depth
    if not result[1] then
      local fields = {
        searcher = index, module = module_name,
        error_type = type_value(result[2]),
      }
      for key, value in next_value, trace_duration(trace, started) do
        fields[key] = value
      end
      add_message(fields, "error_message", result[2], trace.options)
      event(trace, "searcher-error", fields)
      raise(result[2], 0)
    end
    local outcome, result_type = return_description(result, 2)
    local fields = {
      searcher = index, module = module_name,
      outcome = outcome, return_count = result.n - 1, return_type = result_type,
    }
    for key, value in next_value, trace_duration(trace, started) do
      fields[key] = value
    end
    describe_results(fields, "return", result)
    event(trace, "searcher-result", fields)
    if load_trace and outcome == "loader" then
      result[2] = wrap_loader(trace, result[2], index, module_name)
    end
    if outcome == "miss" and trace.include_messages then
      local fields = { searcher = index, module = module_name }
      add_message(fields, "message", result[2], trace.options)
      event(trace, "searcher-message", fields)
    end
    return unpack_values(result, 2, result.n)
  end
  return wrapper
end

local function begin_trace(mode, options)
  if active_trace ~= nil and active_trace.active then
    return nil, "a trace is already active"
  end
  local package_table = rawget_value(globals, "package")
  if type_value(package_table) ~= "table" then return nil, "package table is unavailable" end
  local field = package_field()
  local searchers = rawget_value(package_table, field)
  if type_value(searchers) ~= "table" then return nil, "package." .. field .. " is not a table" end
  local event_limit = bounded_integer(field_options(options, "event_limit"), 4096, 100000)
  local depth_limit = bounded_integer(field_options(options, "depth_limit"), 64, 1024)
  local trace = {
    active = true,
    mode = mode,
    options = options,
    include_messages = field_options(options, "include_messages") == true,
    event_limit = event_limit,
    bytes = 0,
    byte_limit = bounded_integer(field_options(options, "event_byte_limit"), 4 * 1024 * 1024, 16 * 1024 * 1024),
    depth_limit = depth_limit,
    timing_clock = type_value(os_clock) == "function" and "process-cpu" or "unavailable",
    events = json_array(),
    depths = setmetatable_value({}, { __mode = "k" }),
    debug_metadata = field_options(options, "include_debug_metadata") == true,
    truncated = false,
    package_table = package_table,
    field = field,
    searchers = searchers,
    wrappers = {},
    wrapper_originals = {},
    wrapped_indices = {},
  }
  local index_limit = bounded_integer(field_options(options, "searcher_limit"), 256, 4096)
  local upto, more_searchers, terminator = sequence_length(searchers, index_limit)
  trace.index_limit, trace.prefix_length = index_limit, upto
  for index = 1, upto do
    local original = rawget_value(searchers, index)
    if type_value(original) == "function" then
      local wrapper = wrap_searcher(trace, original, index, mode == "load")
      trace.wrappers[index] = { original = original, wrapper = wrapper }
      trace.wrapper_originals[wrapper] = original
      trace.wrapped_indices[#trace.wrapped_indices + 1] = index
      rawset_value(searchers, index, wrapper)
    else
      trace.truncated = true
    end
  end
  trace.truncated = trace.truncated or more_searchers
  trace.limited_searchers = more_searchers
  trace.searcher_termination = terminator
  trace.unreachable_searchers = false
  trace.tail_scan_truncated = false
  if terminator ~= nil then
    trace.unreachable_searchers, trace.tail_scan_truncated = has_searchers_after(
      searchers, terminator, index_limit)
  end
  active_trace = trace
  event(trace, "trace-start", {
    mode = mode, searchers = upto, timing_clock = trace.timing_clock,
  })
  return trace
end

local function public_trace(trace)
  return {
    mode = trace.mode,
    events = M.events(),
    truncated = trace.truncated,
    active = trace.active,
    limited_searchers = trace.limited_searchers,
    searcher_termination = trace.searcher_termination,
    unreachable_searchers = trace.unreachable_searchers,
    tail_scan_truncated = trace.tail_scan_truncated,
    event_limit = trace.event_limit,
    event_byte_limit = trace.byte_limit,
    depth_limit = trace.depth_limit,
    timing_clock = trace.timing_clock,
  }
end

function M.enable_searcher_trace(options)
  local trace, err = begin_trace("searchers", options)
  if trace == nil then return nil, err end
  return public_trace(trace)
end

function M.enable_load_trace(options)
  local trace, err = begin_trace("load", options)
  if trace == nil then return nil, err end
  return public_trace(trace)
end

function M.events()
  local trace = active_trace
  if trace == nil then return json_array() end
  local result = json_array()
  for index, item in ipairs_values(trace.events) do
    local copy = {}
    for key, value in next_value, item do copy[key] = value end
    result[index] = copy
  end
  return result
end

function M.disable_trace()
  local trace = active_trace
  if trace == nil then return { active = false, restored = 0, changed = 0 } end
  trace.active = false
  local restored, changed = 0, 0
  for _, index in ipairs_values(trace.wrapped_indices) do
    local current = rawget_value(trace.searchers, index)
    local original = trace.wrapper_originals[current]
    if original ~= nil then
      if current ~= trace.wrappers[index].wrapper then changed = changed + 1 end
      rawset_value(trace.searchers, index, original)
      restored = restored + 1
    elseif trace.wrappers[index] ~= nil then
      changed = changed + 1
    end
  end
  local prefix_length = sequence_length(trace.searchers, trace.index_limit)
  local field_replaced = not rawequal_value(rawget_value(trace.package_table, trace.field), trace.searchers)
  local package_replaced = not rawequal_value(rawget_value(globals, "package"), trace.package_table)
  local report = {
    active = false,
    restored = restored,
    changed = changed,
    searcher_table_replaced = field_replaced,
    package_table_replaced = package_replaced,
    events = M.events(),
    truncated = trace.truncated or field_replaced or package_replaced or changed > 0
      or prefix_length ~= trace.prefix_length,
  }
  trace.events, trace.options, trace.package_table, trace.searchers = nil, nil, nil, nil
  trace.wrappers, trace.wrapper_originals, trace.wrapped_indices = nil, nil, nil
  active_trace = nil
  return report
end

function M.trace_status()
  if active_trace == nil then return { active = false } end
  return public_trace(active_trace)
end

function M.register_adapter(adapter)
  if type_value(adapter) ~= "table" then return nil, "adapter must be a table" end
  local id = rawget_value(adapter, "id")
  if not valid_adapter_id(id) then
    return nil, "adapter id must start with an ASCII letter or digit and contain only letters, digits, '.', '_' or '-'"
  end
  if rawget_value(adapter, "api_version") ~= ADAPTER_API_VERSION then
    return nil, "unsupported adapter API version"
  end
  if registered_adapters[id] ~= nil then return nil, "adapter id is already registered" end
  if adapter_count >= ADAPTER_LIMIT then return nil, "adapter registration limit reached" end

  local label = rawget_value(adapter, "label")
  if type_value(label) ~= "string" or #label < 1 or #label > 256 then
    return nil, "adapter label must be a string of 1 to 256 bytes"
  end
  local callbacks = {}
  local callback_count = 0
  for _, operation in ipairs_values(ADAPTER_CALLBACKS) do
    local callback = rawget_value(adapter, operation)
    if callback ~= nil then
      if type_value(callback) ~= "function" then
        return nil, "adapter callback '" .. operation .. "' must be a function"
      end
      callbacks[operation] = callback
      callback_count = callback_count + 1
    end
  end
  if callback_count == 0 then return nil, "adapter must provide at least one callback" end

  local semantics, semantics_err = copy_metadata(rawget_value(adapter, "semantics"))
  if semantics_err ~= nil then return nil, "invalid adapter semantics: " .. semantics_err end
  local limitations, limitations_err = copy_metadata(rawget_value(adapter, "limitations"))
  if limitations_err ~= nil then return nil, "invalid adapter limitations: " .. limitations_err end

  registered_adapters[id] = {
    label = label,
    callbacks = callbacks,
    semantics = semantics,
    limitations = limitations,
  }
  adapter_count = adapter_count + 1
  return { id = id, api_version = ADAPTER_API_VERSION }
end

function M.unregister_adapter(id)
  if type_value(id) ~= "string" then return nil, "adapter id must be a string" end
  if registered_adapters[id] == nil then return false end
  registered_adapters[id] = nil
  adapter_count = adapter_count - 1
  return true
end

function M.adapters()
  return adapter_listing()
end

function M.run_adapter(id, operation, input, options)
  if type_value(id) ~= "string" then return nil, "adapter id must be a string" end
  if type_value(operation) ~= "string" then return nil, "adapter operation must be a string" end
  local record = registered_adapters[id]
  if record == nil then return nil, "adapter is not registered" end
  local callback = record.callbacks[operation]
  if callback == nil then return nil, "adapter operation is unavailable" end
  if field_options(options, "allow_execution") ~= true then
    return nil, "adapter execution requires allow_execution = true"
  end

  local ok, value = protected_call(callback, input)
  local report = {
    api_version = ADAPTER_API_VERSION,
    adapter = id,
    operation = operation,
    outcome = ok and "ok" or "adapter-error",
  }
  if not ok then
    report.error_type = type_value(value)
    if field_options(options, "include_messages") == true
      and type_value(value) == "string" then
      report.error_message = string_sub(value, 1, 512)
      if #value > 512 then report.error_message_truncated = true end
    end
    return report
  end

  local data, data_err = json_copy(value, {
    seen = {}, nodes = 0, node_limit = 4096, depth_limit = 16,
    entries = 0, entry_limit = 8192, index_limit = 1000000,
    bytes = 0, byte_limit = 4 * 1024 * 1024, string_limit = 4096,
  }, 0)
  if data_err ~= nil then
    report.outcome = "invalid-adapter-result"
    report.error = data_err
    return report
  end
  report.data = data
  return report
end

return M
