-- Cooperative diagnostics for an initialized ngx_lua worker.

local rawget_value = rawget
local next_value = next
local type_value = type
local string_sub = string.sub
local string_byte = string.byte
local sort = table.sort

local function openresty_state()
  local ngx_table = rawget_value(_G, "ngx")
  local package_table = rawget_value(_G, "package")
  if type_value(ngx_table) ~= "table" or type_value(package_table) ~= "table" then
    return nil
  end
  local config = rawget_value(ngx_table, "config")
  if type_value(config) ~= "table"
    or type_value(rawget_value(config, "ngx_lua_version")) ~= "number" then
    return nil
  end
  return ngx_table, config, package_table
end

local valid_utf8

local function bounded_string(value, limit)
  if type_value(value) ~= "string" then return nil, false, false end
  if not valid_utf8(value) then return nil, false, true end
  if #value > limit then
    local prefix = string_sub(value, 1, limit)
    while #prefix > 0 and not valid_utf8(prefix) do
      prefix = string_sub(prefix, 1, -2)
    end
    return prefix, true, false
  end
  return value, false, false
end

local function has_invalid_utf8(value)
  return type_value(value) == "string" and not valid_utf8(value)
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

local function named_state(values, limit)
  local entries, truncated, visited, invalid_utf8_names = {}, false, 0, 0
  if type_value(values) ~= "table" then return entries, true, invalid_utf8_names end
  local key, value = next_value(values)
  while key ~= nil do
    visited = visited + 1
    if #entries >= limit or visited > limit * 2 then
      truncated = true
      break
    end
    if type_value(key) == "string" then
      if not valid_utf8(key) then
        truncated = true
        invalid_utf8_names = invalid_utf8_names + 1
      elseif #key <= 255 then
        entries[#entries + 1] = {
          name = key,
          value_type = type_value(value),
          truthy = not not value,
        }
      else
        truncated = true
      end
    else
      truncated = true
    end
    key, value = next_value(values, key)
  end
  sort(entries, function(left, right) return left.name < right.name end)
  return entries, truncated, invalid_utf8_names
end

local function searcher_state(package_table)
  local field = "searchers"
  local values = rawget_value(package_table, field)
  if values == nil then
    field = "loaders"
    values = rawget_value(package_table, field)
  end
  local entries, holes = {}, {}
  if type_value(values) ~= "table" then
    return { field = field, available = false, entries = entries, holes = holes }
  end

  -- Searcher tables can be customized or sparse. Find the highest numeric slot
  -- with a bounded raw traversal, then report holes instead of hiding later
  -- registrations behind the first nil entry.
  local max_index, visited, truncated = 0, 0, false
  local key = next_value(values)
  while key ~= nil do
    visited = visited + 1
    if visited > 4096 then
      truncated = true
      break
    end
    if type_value(key) == "number" and key >= 1 and key % 1 == 0 then
      if key > 2147483647 then
        truncated = true
      elseif key > max_index then
        max_index = key
      end
    end
    key = next_value(values, key)
  end

  local reported_max = max_index
  if reported_max > 64 then reported_max = 64 end
  for index = 1, reported_max do
    local searcher = rawget_value(values, index)
    if searcher == nil then
      holes[#holes + 1] = index
    else
      entries[#entries + 1] = {
        index = index,
        value_type = type_value(searcher),
      }
    end
  end
  return {
    field = field,
    available = true,
    entries = entries,
    holes = holes,
    max_index = reported_max,
    truncated = truncated or max_index > 64,
  }
end

local function identify()
  return openresty_state() ~= nil
end

local function snapshot(input)
  local _, config, package_table = openresty_state()
  if config == nil then return { status = "not-ngx-lua" } end
  input = type_value(input) == "table" and input or {}
  local limit = rawget_value(input, "max_names") or 2048
  if type_value(limit) ~= "number" or limit % 1 ~= 0
    or limit < 1 or limit > 4096 then
    return { status = "invalid-limit" }
  end

  local loaded_table = rawget_value(package_table, "loaded")
  local preload_table = rawget_value(package_table, "preload")
  local loaded, loaded_truncated, loaded_invalid_names = named_state(loaded_table, limit)
  local preload, preload_truncated, preload_invalid_names = named_state(preload_table, limit)
  local path_value = rawget_value(package_table, "path")
  local cpath_value = rawget_value(package_table, "cpath")
  local config_value = rawget_value(package_table, "config")
  local path, path_truncated = bounded_string(
    path_value, 65536)
  local cpath, cpath_truncated = bounded_string(
    cpath_value, 65536)
  local package_config, config_truncated = bounded_string(config_value, 4096)
  local lua_version, lua_version_truncated, lua_version_invalid = bounded_string(
    rawget_value(_G, "_VERSION"), 128)
  local jit_table = rawget_value(_G, "jit")
  local jit_version_value = type_value(jit_table) == "table"
    and rawget_value(jit_table, "version") or nil
  local jit_version, jit_version_truncated, jit_version_invalid = bounded_string(
    jit_version_value, 256)
  local subsystem = rawget_value(config, "subsystem")
  local subsystem_value, subsystem_truncated, subsystem_invalid = bounded_string(
    subsystem, 128)
  local ngx_lua_version = rawget_value(config, "ngx_lua_version")
  local nginx_version = rawget_value(config, "nginx_version")
  local function finite_number(value)
    return type_value(value) == "number" and value == value and value - value == 0
  end

  return {
    status = "ok",
    observation = "cooperative-live",
    runtime = {
      family = "ngx_lua",
      lua_version = lua_version,
      jit_version = jit_version,
      ngx_lua_version = finite_number(ngx_lua_version) and ngx_lua_version or nil,
      nginx_version = finite_number(nginx_version) and nginx_version or nil,
      subsystem = subsystem_value,
      openresty_distribution = "not exposed by the public ngx_lua API",
    },
    package = {
      path = path,
      cpath = cpath,
      config = package_config,
      path_type = type_value(path_value),
      cpath_type = type_value(cpath_value),
      config_type = type_value(config_value),
      searchers = searcher_state(package_table),
    },
    loaded = loaded,
    preload = preload,
    limits = {
      names = limit,
      loaded_truncated = loaded_truncated,
      preload_truncated = preload_truncated,
      loaded_non_utf8_names = loaded_invalid_names,
      preload_non_utf8_names = preload_invalid_names,
      package_path_truncated = path_truncated,
      package_path_invalid_utf8 = has_invalid_utf8(path_value),
      package_cpath_truncated = cpath_truncated,
      package_cpath_invalid_utf8 = has_invalid_utf8(cpath_value),
      package_config_truncated = config_truncated,
      package_config_invalid_utf8 = has_invalid_utf8(config_value),
      lua_version_truncated = lua_version_truncated,
      lua_version_invalid_utf8 = lua_version_invalid,
      jit_version_truncated = jit_version_truncated,
      jit_version_invalid_utf8 = jit_version_invalid,
      subsystem_truncated = subsystem_truncated,
      subsystem_invalid_utf8 = subsystem_invalid,
    },
    limitations = {
      "The snapshot describes this worker's current Lua VM, not every worker or the master process.",
      "The OpenResty distribution version and lua_code_cache setting are not exposed here.",
      "package.path and package.cpath are effective VM strings; custom searchers may use other rules.",
    },
  }
end

return {
  api_version = 1,
  id = "openresty-ngx-lua",
  label = "OpenResty-compatible ngx_lua environment",
  semantics = {
    state = "Passively reports this worker's runtime, effective package paths, loaded modules, preloads, and searcher slots.",
    selection = "Does not resolve candidates or invoke searchers; use explicit runtime tracing to observe require behavior.",
  },
  limitations = {
    "The adapter identifies ngx_lua, not the OpenResty distribution or exact OpenResty release.",
    "Snapshot callbacks run in the application process and may access live process state.",
    "The adapter does not invoke require, preload loaders, or custom searchers.",
    "Paths may reveal deployment details; do not expose diagnostic endpoints publicly.",
  },
  identify = identify,
  snapshot = snapshot,
}
