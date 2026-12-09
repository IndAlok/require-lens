-- Cooperative diagnostics for an initialized Lua process.
-- Snapshotting is passive; probe_searchers and tracing execute application code.

local globals = type(_G) == "table" and _G or {}
local rawget_value = rawget
local rawset_value = rawset
local next_value = next
local type_value = type
local sort = table.sort
local ipairs_values = ipairs
local unpack_values = table.unpack or unpack
local math_floor = math.floor
local math_max = math.max
local math_huge = math.huge
local string_sub = string.sub
local string_gsub = string.gsub
local string_byte = string.byte
local debug_table = rawget_value(globals, "debug")
local debug_getinfo = type_value(debug_table) == "table"
  and rawget_value(debug_table, "getinfo") or nil
local pack_select = select
local protected_call = pcall
local raise = error
local tostring_value = tostring

local M = { API_VERSION = 1 }
local ADAPTER_API_VERSION = 1
local ADAPTER_LIMIT = 32
local SNAPSHOT_STRING_LIMIT = 65536
local SNAPSHOT_NAME_LIMIT = 4096
local SNAPSHOT_NAME_BYTES = 1024 * 1024
local SNAPSHOT_DIFF_STRING_LIMIT = 4096
local ADAPTER_CALLBACKS = {
  "identify", "snapshot", "inspect", "enrich", "cache", "findings",
}

local registered_adapters = {}
local adapter_count = 0

local function json_copy(value, state, depth)
  local value_type = type_value(value)
  if value == nil or value_type == "boolean" then return value end
  if value_type == "string" then
    if #value > state.string_limit then return nil, "string limit exceeded" end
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
  local result = {}
  local key_kind, numeric_count, max_numeric = nil, 0, 0
  local key, child = next_value(value)
  while key ~= nil do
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
  local result = {}
  for id, record in next_value, registered_adapters do
    local operations = {}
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
  sort(result, function(a, b) return a.id < b.id end)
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

local function max_entries(options)
  return bounded_integer(field_options(options, "entry_limit"), 4096, 100000)
end

local function bounded_string(value, limit)
  if type_value(value) ~= "string" then return nil, false end
  if #value > limit then return string_sub(value, 1, limit), true end
  return value, false
end

local function package_field(package_table)
  local jit_table = rawget_value(globals, "jit")
  local jit_version = type_value(jit_table) == "table"
    and rawget_value(jit_table, "version") or nil
  if type_value(jit_version) == "string"
    and string_sub(jit_version, 1, 7) == "LuaJIT " then
    return "loaders"
  end
  if rawget_value(globals, "_VERSION") == "Lua 5.1" then return "loaders" end
  if type_value(package_table) == "table"
    and type_value(rawget_value(package_table, "searchers")) == "table" then
    return "searchers"
  end
  return "loaders"
end

local function sequence_length(value, limit)
  local length = 0
  while length < limit do
    if rawget_value(value, length + 1) == nil then
      return length, false, length + 1
    end
    length = length + 1
  end
  if rawget_value(value, length + 1) == nil then
    return length, false, length + 1
  end
  return length, true, nil
end

local function has_searchers_after(searchers, terminator, limit)
  local scanned, key = 0, next_value(searchers)
  while key ~= nil and scanned < limit do
    scanned = scanned + 1
    if type_value(key) == "number" and key > terminator
      and key == math_floor(key) then
      return true, false
    end
    key = next_value(searchers, key)
  end
  return false, key ~= nil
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
    result.function_kind = "lua"
  elseif what == "C" then
    result.function_kind = "c"
  end
  if include_debug_metadata then
    local source = rawget_value(info, "source")
    if type_value(source) == "string" then
      result.source = string_sub(source, 1, 4096)
      if #source > 4096 then result.source_truncated = true end
    end
    local line = rawget_value(info, "linedefined")
    if type_value(line) == "number" then result.definition_line = line end
  end
  return result
end

local function collect_named(table_value, limit)
  local result, count, scanned, bytes, truncated = {}, 0, 0, 0, false
  if type_value(table_value) ~= "table" then return result, false end
  local key, value = next_value(table_value)
  while key ~= nil do
    scanned = scanned + 1
    if scanned > limit then
      truncated = true
      break
    end
    if type_value(key) == "string" then
      count = count + 1
      if #key > SNAPSHOT_NAME_LIMIT or bytes + #key > SNAPSHOT_NAME_BYTES then
        truncated = true
        break
      end
      bytes = bytes + #key
      result[#result + 1] = {
        name = key,
        value_type = type_value(value),
        truthy = value ~= false,
      }
    end
    key, value = next_value(table_value, key)
    if scanned >= limit and key ~= nil then
      truncated = true
      break
    end
  end
  sort(result, function(a, b) return a.name < b.name end)
  return result, truncated, count
end

local function describe_searchers(package_table, limit, include_debug_metadata)
  local field = package_field(package_table)
  local searchers = type_value(package_table) == "table"
    and rawget_value(package_table, field) or nil
  local result = {
    field = field, entries = {}, length = 0, truncated = false,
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
    result.entries[#result.entries + 1] = entry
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
  local implementation, implementation_truncated
  if type_value(jit_version) == "string" then
    implementation, implementation_truncated = bounded_string(jit_version, 256)
  else
    implementation = version
    implementation_truncated = version_truncated
  end
  local runtime = {
    version = version,
    version_type = type_value(raw_version),
    version_truncated = version_truncated or nil,
    implementation = implementation,
    implementation_truncated = implementation_truncated or nil,
  }

  local state = {
    schema_version = 1,
    observation = "cooperative-live",
    runtime = runtime,
    package = {},
    limitations = {
      "Only public package-table fields are observed; the runtime registry may hold different tables.",
      "CWD, environment values and native loader state are not queried.",
      "Runtime and package strings are bounded; truncated fields are marked.",
      "Loaded and preloaded values are represented by type and truthiness only.",
      "Registered adapter metadata is listed without invoking adapter callbacks.",
    },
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

local function bounded_array_length(value, limit)
  if type_value(value) ~= "table" then return 0, true end
  for index = 1, limit do
    if rawget_value(value, index) == nil then
      local key, scanned = next_value(value), 0
      while key ~= nil and scanned < limit do
        scanned = scanned + 1
        if type_value(key) ~= "number" or key < 1 or key >= index
          or key ~= math_floor(key) then
          return index - 1, true
        end
        key = next_value(value, key)
      end
      return index - 1, key ~= nil
    end
  end
  local key, scanned = next_value(value), 0
  while key ~= nil and scanned < limit do
    scanned = scanned + 1
    if type_value(key) ~= "number" or key < 1 or key > limit
      or key ~= math_floor(key) then
      return limit, true
    end
    key = next_value(value, key)
  end
  return limit, key ~= nil
end

function M.compare_snapshots(left, right, options)
  local function valid_snapshot(value)
    return type_value(value) == "table"
      and rawget_value(value, "schema_version") == 1
      and rawget_value(value, "observation") == "cooperative-live"
      and type_value(rawget_value(value, "runtime")) == "table"
      and type_value(rawget_value(value, "package")) == "table"
  end
  if not valid_snapshot(left) or not valid_snapshot(right) then
    return nil, "both inputs must be schema v1 cooperative-live snapshots"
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
    changes = {},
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
      sort(names)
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

function M.describe_searchers(options)
  return M.snapshot(options).package.searchers
end

local function message_text(value, options)
  if field_options(options, "include_messages") ~= true or type_value(value) ~= "string" then
    return nil
  end
  local limit = bounded_integer(field_options(options, "message_limit"), 512, 4096)
  return string_sub(value, 1, limit)
end

function M.probe_searchers(name, options)
  if type_value(name) ~= "string" then
    return nil, "module name must be a string"
  end
  local name_limit = bounded_integer(field_options(options, "name_limit"), 4096, 65536)
  if #name > name_limit then return nil, "module name exceeds the diagnostic limit" end

  local package_table = rawget_value(globals, "package")
  if type_value(package_table) ~= "table" then
    return nil, "package table is unavailable"
  end
  local field = package_field(package_table)
  local searchers = rawget_value(package_table, field)
  if type_value(searchers) ~= "table" then
    return nil, "package." .. field .. " is not a table"
  end
  local limit = bounded_integer(field_options(options, "searcher_limit"), 256, 4096)
  local length, more_searchers, terminator = sequence_length(searchers, limit)
  local unreachable, tail_scan_truncated = false, false
  if terminator ~= nil then
    unreachable, tail_scan_truncated = has_searchers_after(searchers, terminator, limit)
  end
  local loaded = rawget_value(package_table, "loaded")
  local loaded_value = type_value(loaded) == "table" and rawget_value(loaded, name) or nil
  local report = {
    schema_version = 1,
    operation = "probe-searchers",
    runtime = rawget_value(globals, "_VERSION"),
    searchers_field = field,
    searchers_available = length,
    searcher_termination = terminator,
    unreachable_searchers = unreachable,
    tail_scan_truncated = tail_scan_truncated,
    module = name,
    searchers = {},
    limitations = {
      "Invokes searchers in the public package table; custom code may have arbitrary side effects.",
      "Does not invoke the returned loader or establish that the module will load.",
      "Does not inspect runtime registry tables or custom require implementations.",
    },
  }
  if loaded_value ~= nil and loaded_value ~= false then
    report.outcome = "already-loaded"
    report.loaded_value_type = type_value(loaded_value)
    return report
  end

  for index = 1, length do
    local searcher = rawget_value(searchers, index)
    if type_value(searcher) ~= "function" then
      report.searchers[#report.searchers + 1] = {
        index = index, outcome = "invalid-searcher", value_type = type_value(searcher),
      }
      report.outcome = "searcher-error"
      report.error = { kind = "invalid-searcher" }
      return report
    end
    local results = pack(protected_call(searcher, name))
    if not results[1] then
      local entry = { index = index, outcome = "error", error_type = type_value(results[2]) }
      entry.error_message = message_text(results[2], options)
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
    elseif returned_type == "string" then
      entry.outcome = "miss"
      entry.message = message_text(returned, options)
    else
      entry.outcome = "no-loader"
    end
    report.searchers[#report.searchers + 1] = entry
  end
  report.outcome = more_searchers and "uncertain" or "not-found"
  if more_searchers then report.searchers_truncated = true end
  return report
end

local active_trace
local TRACE_STRING_LIMIT = 4096

local function return_description(results, offset)
  local first = results[offset]
  local value_type = type_value(first)
  if first == nil then return "nil", value_type end
  if value_type == "string" then return "miss", value_type end
  if value_type == "function" then return "loader", value_type end
  return "other", value_type
end

local function event(trace, kind, fields)
  if not trace.active then return end
  if #trace.events >= trace.event_limit then
    trace.truncated = true
    return
  end
  local item = { sequence = #trace.events + 1, kind = kind, depth = trace.depth }
  for key, value in next_value, fields or {} do
    local value_type = type_value(value)
    if value_type == "string" then
      if #value > TRACE_STRING_LIMIT then
        item[key] = string_sub(value, 1, TRACE_STRING_LIMIT)
        item[key .. "_truncated"] = true
      else
        item[key] = value
      end
    elseif value_type == "number" or value_type == "boolean" then
      item[key] = value
    end
  end
  trace.events[#trace.events + 1] = item
end

local function wrap_loader(trace, loader, index, module_name)
  local wrapper
  wrapper = function(...)
    if not trace.active then return loader(...) end
    event(trace, "loader-start", { searcher = index, module = module_name })
    trace.depth = trace.depth + 1
    local result = pack(protected_call(loader, ...))
    trace.depth = trace.depth - 1
    if not result[1] then
      local fields = {
        searcher = index,
        module = module_name,
        error_type = type_value(result[2]),
      }
      fields.error_message = message_text(result[2], trace.options)
      event(trace, "loader-error", fields)
      raise(result[2], 0)
    end
    event(trace, "loader-finish", {
      searcher = index, module = module_name,
      result_count = result.n - 1, result_type = type_value(result[2]),
    })
    return unpack_values(result, 2, result.n)
  end
  return wrapper
end

local function wrap_searcher(trace, searcher, index, load_trace)
  local wrapper
  wrapper = function(...)
    if not trace.active then return searcher(...) end
    if trace.depth >= trace.depth_limit then
      trace.truncated = true
      return searcher(...)
    end
    local args = pack(...)
    local module_name = type_value(args[1]) == "string" and args[1] or nil
    event(trace, "searcher-start", { searcher = index, module = module_name })
    trace.depth = trace.depth + 1
    local result = pack(protected_call(searcher, unpack_values(args, 1, args.n)))
    trace.depth = trace.depth - 1
    if not result[1] then
      local fields = {
        searcher = index, module = module_name,
        error_type = type_value(result[2]),
      }
      fields.error_message = message_text(result[2], trace.options)
      event(trace, "searcher-error", fields)
      raise(result[2], 0)
    end
    local outcome, result_type = return_description(result, 2)
    event(trace, "searcher-result", {
      searcher = index, module = module_name,
      outcome = outcome, return_count = result.n - 1, return_type = result_type,
    })
    if load_trace and outcome == "loader" then
      result[2] = wrap_loader(trace, result[2], index, module_name)
    end
    if outcome == "miss" and trace.include_messages then
      local fields = { searcher = index, module = module_name,
        message = message_text(result[2], trace.options) }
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
  local field = package_field(package_table)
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
    depth_limit = depth_limit,
    events = {},
    depth = 0,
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
  for index = 1, upto do
    local original = rawget_value(searchers, index)
    if type_value(original) == "function" then
      local wrapper = wrap_searcher(trace, original, index, mode == "load")
      trace.wrappers[index] = { original = original, wrapper = wrapper }
      trace.wrapper_originals[wrapper] = original
      trace.wrapped_indices[#trace.wrapped_indices + 1] = index
      rawset_value(searchers, index, wrapper)
    end
  end
  trace.limited_searchers = more_searchers
  trace.searcher_termination = terminator
  trace.unreachable_searchers = false
  trace.tail_scan_truncated = false
  if terminator ~= nil then
    trace.unreachable_searchers, trace.tail_scan_truncated = has_searchers_after(
      searchers, terminator, index_limit)
  end
  active_trace = trace
  event(trace, "trace-start", { mode = mode, searchers = upto })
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
    depth_limit = trace.depth_limit,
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
  if trace == nil then return {} end
  local result = {}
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
      rawset_value(trace.searchers, index, original)
      restored = restored + 1
    elseif trace.wrappers[index] ~= nil then
      changed = changed + 1
    end
  end
  local report = {
    active = false,
    restored = restored,
    changed = changed,
    searcher_table_replaced = rawget_value(trace.package_table, trace.field) ~= trace.searchers,
    package_table_replaced = rawget_value(globals, "package") ~= trace.package_table,
    events = M.events(),
    truncated = trace.truncated,
  }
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
