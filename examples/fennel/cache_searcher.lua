-- Reference Fennel searcher with a bounded, content-keyed bytecode cache.
-- This runs compiler and module code only when the application requires a module.
local M = {}

local MAGIC = "REQUIRE-LENS-FENNEL-1\n"
local MAX_INPUT = 1024 * 1024
local MAX_RECORD = 8 * 1024 * 1024
local MAX_DEPENDENCIES = 16
local MAX_OPTIONS = 64
local MAX_EVENTS = 256
local MAX_HISTORY_ENTRIES = 64
local MAX_HISTORY_BYTES = 8 * 1024 * 1024
local WEAK_VALUES = { __mode = "v" }
local HEX_DIGITS = "0123456789abcdef"
local PUC_BYTECODE_HEADERS = {
  ["Lua 5.1"] = 12,
  ["Lua 5.2"] = 18,
  ["Lua 5.3"] = 33,
  ["Lua 5.4"] = 31,
  ["Lua 5.5"] = 40,
}

local function rawget_value(table_value, key)
  return rawget(table_value, key)
end

local function join(directory, name)
  local separator = package.config and package.config:sub(1, 1) or "/"
  local last = directory:sub(-1)
  if last == "/" or last == "\\" then return directory .. name end
  return directory .. separator .. name
end

local function read_file(path, limit)
  local file, err = io.open(path, "rb")
  if not file then return nil, err end
  local pieces, total = {}, 0
  while true do
    local chunk, read_err = file:read(65536)
    if read_err then
      file:close()
      return nil, read_err
    end
    if chunk == nil then break end
    total = total + #chunk
    if total > limit then
      file:close()
      return nil, "file exceeds the reference cache input limit"
    end
    pieces[#pieces + 1] = chunk
  end
  local ok, close_err = file:close()
  if not ok then return nil, close_err end
  return table.concat(pieces)
end

local function field(parts, value)
  local length = tostring(#value)
  local size = (parts.bytes or 0) + #length + 1 + #value
  if size + #MAGIC + 16 > MAX_RECORD then return false end
  parts.bytes = size
  parts[#parts + 1] = length
  parts[#parts + 1] = ":"
  parts[#parts + 1] = value
  return true
end

local function number_text(value)
  if value ~= value or value == math.huge or value == -math.huge then return nil end
  return string.format("%.17g", value)
end

local function option_fingerprint(options)
  local keys = {}
  for key in next, options do
    if type(key) ~= "string" or #key > 4096 then
      return nil, "invalid compiler option key"
    end
    keys[#keys + 1] = key
    if #keys > MAX_OPTIONS then return nil, "too many compiler options" end
  end
  table.sort(keys)
  local parts = {}
  for _, key in ipairs(keys) do
    local value = rawget_value(options, key)
    local value_type = type(value)
    local encoded
    if value_type == "string" then
      if #value > MAX_INPUT then return nil, "compiler option value exceeds the reference limit" end
      encoded = "s" .. value
    elseif value_type == "boolean" then
      encoded = value and "b1" or "b0"
    elseif value_type == "number" then
      encoded = number_text(value)
      if encoded then encoded = "n" .. encoded end
    else
      return nil, "compiler option '" .. key .. "' is not a scalar"
    end
    if encoded == nil then return nil, "compiler option '" .. key .. "' is not finite" end
    if not (field(parts, key) and field(parts, encoded)) then
      return nil, "compiler options exceed the reference record limit"
    end
  end
  return table.concat(parts)
end

local function content_key(value)
  -- A non-cryptographic filename key is safe here because every cache hit
  -- must also match the complete stored fingerprint byte for byte.
  local hash = 5381
  for index = 1, #value do
    hash = (hash * 33 + value:byte(index)) % 4294967296
  end
  local digits = {}
  for index = 8, 1, -1 do
    local digit = hash % 16
    digits[index] = HEX_DIGITS:sub(digit + 1, digit + 1)
    hash = math.floor(hash / 16)
  end
  return table.concat(digits)
end

local function identity_value(value)
  local value_type = type(value)
  if value_type == "string" then return value end
  if value_type == "number" then return number_text(value) or "non-finite" end
  if value_type == "boolean" then return value and "true" or "false" end
  return ""
end

local function runtime_identity(cache_context)
  local jit_table = rawget(_G, "jit")
  local jit_version = type(jit_table) == "table" and identity_value(rawget(jit_table, "version")) or ""
  local jit_arch = type(jit_table) == "table" and identity_value(rawget(jit_table, "arch")) or ""
  local jit_os = type(jit_table) == "table" and identity_value(rawget(jit_table, "os")) or ""
  local jit_version_num = type(jit_table) == "table" and identity_value(rawget(jit_table, "version_num")) or ""
  local version = identity_value(_VERSION)
  local header_length
  if jit_version ~= "" then
    if jit_arch == "" or jit_os == "" or jit_version_num == "" then
      return nil, "LuaJIT runtime identity is incomplete"
    end
    header_length = 5
  else
    header_length = PUC_BYTECODE_HEADERS[version]
    if header_length == nil then return nil, "unsupported PUC Lua bytecode header" end
  end
  if type(string.dump) ~= "function" then return nil, "runtime cannot identify bytecode format" end
  local dumped_ok, dumped = pcall(string.dump, function() return 1 end)
  if not dumped_ok or type(dumped) ~= "string" or #dumped < header_length then
    return nil, "runtime bytecode header is unavailable"
  end
  local expected_signature = jit_version ~= "" and "\27LJ" or "\27Lua"
  if dumped:sub(1, #expected_signature) ~= expected_signature then
    return nil, "runtime bytecode signature does not match its runtime family"
  end
  local runtime_header = dumped:sub(1, header_length)
  local math_table = rawget(_G, "math")
  local max_integer = type(math_table) == "table" and identity_value(rawget(math_table, "maxinteger")) or ""
  return version .. "\0" .. jit_version .. "\0" .. jit_arch .. "\0" .. jit_os
    .. "\0" .. jit_version_num .. "\0" .. max_integer
    .. "\0" .. runtime_header .. "\0" .. cache_context
end

local function make_fingerprint(fennel, module_name, path, source, dependencies, options, cache_context)
  if type(module_name) ~= "string" or #module_name > 4096
    or type(path) ~= "string" or #path > 4096 then
    return nil, "module name or resolved path exceeds the reference limit"
  end
  if type(dependencies) ~= "table" then return nil, "tracked dependencies must be an array" end
  local option_text, option_err = option_fingerprint(options)
  if option_text == nil then return nil, option_err end
  local parts = {}
  local compiler = identity_value(rawget_value(fennel, "version"))
  local identity, identity_err = runtime_identity(cache_context)
  if identity == nil then return nil, identity_err end
  local too_large = "cache fingerprint exceeds the reference record limit"
  if not (field(parts, module_name) and field(parts, path) and field(parts, source)
    and field(parts, compiler ~= "" and compiler or "unknown")
    and field(parts, identity) and field(parts, option_text)) then return nil, too_large end

  local max_index = 0
  for index in next, dependencies do
    if type(index) ~= "number" or index < 1 or index > MAX_DEPENDENCIES
      or index % 1 ~= 0 then
      return nil, "tracked dependencies must be a bounded dense array"
    end
    if index > max_index then max_index = index end
  end
  local macro_dependencies = {}
  for index = 1, max_index do
    local entry = rawget_value(dependencies, index)
    if entry == nil then return nil, "tracked dependencies contain a hole" end
    local dependency, macro_module
    if type(entry) == "string" then
      dependency = entry
    elseif type(entry) == "table" then
      dependency = rawget_value(entry, "path")
      macro_module = rawget_value(entry, "macro_module")
    end
    if type(dependency) ~= "string" or #dependency > 4096
      or (macro_module ~= nil and (type(macro_module) ~= "string" or #macro_module > 4096)) then
      return nil, "invalid tracked dependency entry"
    end
    local content, err = read_file(dependency, MAX_INPUT)
    if content == nil then return nil, "tracked dependency unavailable: " .. dependency .. ": " .. tostring(err) end
    if not (field(parts, dependency) and field(parts, content)) then return nil, too_large end
    if macro_module ~= nil then
      if macro_dependencies[macro_module] ~= nil then
        return nil, "duplicate tracked macro dependency: " .. macro_module
      end
      macro_dependencies[macro_module] = dependency .. "\0" .. content
    end
  end
  return table.concat(parts), macro_dependencies
end

local function macro_module_table(fennel)
  local value = rawget_value(fennel, "macroLoaded") or rawget_value(fennel, "macro-loaded")
  if type(value) == "table" then return value end
  return nil
end

local function macro_cache_ready(instance, fennel, dependencies)
  local count = 0
  for module_name, signature in pairs(dependencies) do
    count = count + 1
    local loaded = macro_module_table(fennel)
    if loaded == nil then
      return false, "Fennel does not expose its macro cache"
    end
    local current = rawget_value(loaded, module_name)
    if current ~= nil then
      local known = instance.known_macro_modules[module_name]
      if known == nil or not rawequal(known.value, current) then
        return false, "tracked macro was already loaded before its source state was observed"
      end
      if known.signature ~= signature then
        return false, "tracked macro source changed while Fennel still has the previous macro loaded"
      end
    end
  end
  return true, count
end

local function snapshot_macro_modules(fennel, dependencies)
  local snapshot = {}
  local loaded = macro_module_table(fennel)
  for module_name in pairs(dependencies) do
    if loaded then snapshot[module_name] = rawget_value(loaded, module_name) end
  end
  return snapshot
end

local function remember_new_macro_modules(remember, fennel, dependencies, before)
  local loaded = macro_module_table(fennel)
  if loaded == nil then return end
  for module_name, signature in pairs(dependencies) do
    local after = rawget_value(loaded, module_name)
    if before[module_name] == nil and after ~= nil then
      local size = #signature + (type(after) == "string" and #after or 0)
      remember(module_name, setmetatable({ value = after, signature = signature }, WEAK_VALUES), size)
    end
  end
end

local function parse_record(record)
  if #record > MAX_RECORD or record:sub(1, #MAGIC) ~= MAGIC then return nil end
  local length_start = #MAGIC + 1
  local newline = record:find("\n", length_start, true)
  if not newline then return nil end
  local length_text = record:sub(length_start, newline - 1)
  if not length_text:match("^%d+$") then return nil end
  local fingerprint_length = tonumber(length_text)
  if not fingerprint_length or fingerprint_length > MAX_RECORD then return nil end
  local start = newline + 1
  local finish = start + fingerprint_length - 1
  if finish >= #record then return nil end
  return record:sub(start, finish), record:sub(finish + 1)
end

local function load_bytecode(bytecode, path)
  local jit = type(rawget(_G, "jit")) == "table"
  local magic = jit and "\27LJ" or "\27Lua"
  if bytecode:sub(1, #magic) ~= magic then return nil, "wrong bytecode signature" end
  if _VERSION == "Lua 5.1" and not jit then return loadstring(bytecode, "@" .. path) end
  return load(bytecode, "@" .. path, "b")
end

local function atomic_write(path, record, directory)
  -- Lua's io.open does not expose exclusive-create flags. Use the runtime's
  -- temporary-name generator for a same-directory staging path, then rename
  -- only after the complete record is closed. Keep the cache directory private.
  for _ = 1, 32 do
    local seed = os.tmpname()
    local leaf = seed and seed:match("([^/\\]+)$")
    if seed then os.remove(seed) end
    if not leaf then return nil, "cannot obtain a temporary name" end
    local temporary = join(directory, "." .. leaf .. ".tmp")
    local existing = io.open(temporary, "rb")
    if existing then
      existing:close()
    else
      local file, open_err = io.open(temporary, "wb")
      if file then
        local ok, err = file:write(record)
        local closed, close_err = file:close()
        if not ok or not closed then
          os.remove(temporary)
          return nil, err or close_err or "temporary cache write failed"
        end
        local renamed, rename_err = os.rename(temporary, path)
        if renamed then return true end
        os.remove(temporary)
        return nil, rename_err or "atomic cache rename failed"
      end
      if open_err then return nil, open_err end
    end
  end
  return nil, "cannot reserve a temporary cache file"
end

local function limit(options, key, maximum)
  local n = rawget_value(options, key)
  if n == nil then return maximum end
  assert(type(n) == "number" and n >= 0 and n <= maximum and n == math.floor(n),
    key .. " must be an integer between 0 and " .. maximum)
  return n
end

local function history(instance, max_entries, max_bytes)
  local values, weights, queue, bytes = {}, {}, {}, 0
  local function forget(index)
    local key = table.remove(queue, index)
    bytes = bytes - weights[key]
    weights[key], values[key] = nil, nil
  end
  local function remember(key, value, size)
    if weights[key] then
      for index = 1, #queue do
        if queue[index] == key then forget(index); break end
      end
    end
    size = size + #key
    if size > max_bytes or max_entries == 0 then
      instance.history_truncated = true
      return
    end
    while #queue >= max_entries or bytes + size > max_bytes do
      forget(1)
      instance.history_truncated = true
    end
    bytes, queue[#queue + 1] = bytes + size, key
    weights[key], values[key] = size, value
  end
  return values, remember
end

local function add_event(instance, kind, fields)
  if #instance.events == instance.event_limit then
    instance.events_truncated = true
    instance.events_dropped = math.min(instance.events_dropped + 1, 1000000000)
    if instance.event_limit == 0 then return end
    table.remove(instance.events, 1)
  end
  local event = { kind = kind }
  for key, value in pairs(fields or {}) do
    if type(value) == "string" and #value > 4096 then
      value, event.truncated = value:sub(1, 4096), true
    end
    event[key] = value
  end
  instance.events[#instance.events + 1] = event
end

function M.new(options)
  assert(type(options) == "table", "options table required")
  local fennel = rawget_value(options, "fennel")
  local path = rawget_value(options, "path")
  local cache_dir = rawget_value(options, "cache_dir")
  assert(type(fennel) == "table", "Fennel module required")
  assert(type(rawget_value(fennel, "searchModule")) == "function", "Fennel searchModule API required")
  assert(type(rawget_value(fennel, "compileString")) == "function", "Fennel compileString API required")
  assert(type(rawget_value(fennel, "loadCode")) == "function", "Fennel loadCode API required")
  assert(type(path) == "string" and #path <= 4096, "bounded Fennel path required")
  assert(type(cache_dir) == "string" and #cache_dir <= 4096, "bounded cache directory required")

  local compiler_options = rawget_value(options, "compiler_options")
  local tracked_dependencies = rawget_value(options, "tracked_dependencies")
  local cache_context = rawget_value(options, "cache_context")
  if compiler_options == nil then compiler_options = {} end
  if tracked_dependencies == nil then tracked_dependencies = {} end
  if cache_context == nil then cache_context = "" end
  assert(type(compiler_options) == "table", "compiler_options must be a table")
  assert(type(tracked_dependencies) == "table", "tracked_dependencies must be a table")
  assert(type(cache_context) == "string" and #cache_context <= 4096,
    "cache_context must be a string of at most 4096 bytes")

  local instance = { events = {}, events_dropped = 0, events_truncated = false,
    event_limit = limit(options, "event_limit", MAX_EVENTS), history_truncated = false }
  local entries = limit(options, "history_limit", MAX_HISTORY_ENTRIES)
  local bytes = limit(options, "history_bytes", MAX_HISTORY_BYTES)
  local remember_fingerprint, remember_macro
  instance.previous_fingerprints, remember_fingerprint = history(instance, entries, bytes)
  instance.known_macro_modules, remember_macro = history(instance, entries, bytes)
  local function searcher(module_name)
    if type(module_name) ~= "string" or #module_name > 4096 then
      return "module name must be a string of at most 4096 bytes"
    end
    local source_path, search_error = fennel.searchModule(module_name, path)
    if source_path == nil then return search_error or "Fennel module not found" end
    if type(source_path) ~= "string" or #source_path > 4096 then
      return "resolved Fennel path exceeds the reference limit"
    end
    return function(...)
      local source, read_err = read_file(source_path, MAX_INPUT)
      if source == nil then error("cannot read Fennel source: " .. tostring(read_err), 0) end
      local dependencies = rawget_value(tracked_dependencies, module_name)
      if dependencies == nil then dependencies = {} end
      local fingerprint, macro_dependencies = make_fingerprint(
        fennel, module_name, source_path, source, dependencies, compiler_options, cache_context)
      local fingerprint_err
      if fingerprint == nil then fingerprint_err = macro_dependencies end
      if type(macro_dependencies) ~= "table" then macro_dependencies = {} end
      local artifact
      local cache_allowed = false
      if fingerprint ~= nil then
        local prior = instance.previous_fingerprints[module_name]
        if prior ~= nil and prior ~= fingerprint then
          add_event(instance, "cache-invalidated", {
            module = module_name, reason = "source, dependency, compiler, runtime, or option changed",
          })
        end
        local ready, cache_reason = macro_cache_ready(instance, fennel, macro_dependencies)
        cache_allowed = ready
        if not ready then
          add_event(instance, "cache-bypass", { module = module_name, reason = cache_reason })
        else
          artifact = join(cache_dir, content_key(fingerprint) .. ".fnc")
          local record, cache_err = read_file(artifact, MAX_RECORD)
          if record ~= nil then
            local stored_fingerprint, bytecode = parse_record(record)
            if stored_fingerprint == nil then
              add_event(instance, "cache-corrupt", {
                module = module_name, path = artifact, reason = "invalid cache record",
              })
            elseif stored_fingerprint == fingerprint then
              -- Recheck inputs just before using an artifact. The cache key is
              -- exact, but files can still change while this loader runs.
              local current_source, current_source_err = read_file(source_path, MAX_INPUT)
              local current_fingerprint, current_macros
              if current_source ~= nil then
                current_fingerprint, current_macros = make_fingerprint(
                  fennel, module_name, source_path, current_source, dependencies,
                  compiler_options, cache_context)
              end
              local still_ready = current_fingerprint ~= nil
                and current_fingerprint == fingerprint
                and macro_cache_ready(instance, fennel,
                  type(current_macros) == "table" and current_macros or {})
              if still_ready then
                local chunk, bytecode_err = load_bytecode(bytecode, source_path)
                if chunk then
                  remember_fingerprint(module_name, fingerprint, #fingerprint)
                  add_event(instance, "cache-hit", { module = module_name, path = artifact })
                  return chunk(...)
                end
                add_event(instance, "cache-corrupt", {
                  module = module_name, path = artifact, reason = bytecode_err or "invalid bytecode",
                })
              else
                if current_source ~= nil then source = current_source end
                if current_fingerprint ~= nil then fingerprint = current_fingerprint end
                if type(current_macros) == "table" then macro_dependencies = current_macros end
                cache_allowed = false
                add_event(instance, "cache-bypass", {
                  module = module_name,
                  reason = current_source_err or "inputs changed while checking the cache",
                })
              end
            else
              add_event(instance, "cache-key-collision", { module = module_name, path = artifact })
            end
          elseif cache_err then
            add_event(instance, "cache-read-miss", { module = module_name, reason = cache_err })
          else
            add_event(instance, "cache-miss", { module = module_name, path = artifact })
          end
        end
      else
        add_event(instance, "cache-bypass", { module = module_name, reason = fingerprint_err })
      end

      local macro_modules_before = snapshot_macro_modules(fennel, macro_dependencies)

      local compile_options = {}
      for key, value in next, compiler_options do compile_options[key] = value end
      compile_options.filename = source_path
      local compiled_ok, lua_source = pcall(fennel.compileString, source, compile_options)
      if not compiled_ok then
        add_event(instance, "compile-error", { module = module_name, error_type = type(lua_source) })
        error(lua_source, 0)
      end
      if type(lua_source) ~= "string" or #lua_source > MAX_INPUT then
        add_event(instance, "compile-error", { module = module_name, error_type = "invalid output" })
        error("compiled Lua source exceeds the reference cache limit", 0)
      end
      add_event(instance, "source-compiled", { module = module_name, path = source_path })
      local load_ok, chunk = pcall(fennel.loadCode, lua_source, nil, source_path)
      if not load_ok then
        add_event(instance, "compile-error", { module = module_name, error_type = type(chunk) })
        error(chunk, 0)
      end

      local current_source, current_source_err = read_file(source_path, MAX_INPUT)
      local current_fingerprint, current_macros
      if current_source ~= nil then
        current_fingerprint, current_macros = make_fingerprint(
          fennel, module_name, source_path, current_source, dependencies,
          compiler_options, cache_context)
      end
      local stable_inputs = fingerprint ~= nil and current_fingerprint == fingerprint
      if stable_inputs then
        remember_new_macro_modules(remember_macro, fennel, macro_dependencies, macro_modules_before)
        local ready, cache_reason = macro_cache_ready(instance, fennel, macro_dependencies)
        cache_allowed = cache_allowed and ready
        if not ready then
          add_event(instance, "cache-bypass", { module = module_name, reason = cache_reason })
        else
          remember_fingerprint(module_name, fingerprint, #fingerprint)
        end
      else
        cache_allowed = false
        add_event(instance, "cache-bypass", {
          module = module_name,
          reason = current_source_err or "source or tracked dependencies changed during compilation",
        })
      end

      if cache_allowed and stable_inputs and type(string.dump) == "function" then
        local dumped_ok, bytecode = pcall(string.dump, chunk)
        if dumped_ok and type(bytecode) == "string" and #bytecode <= MAX_RECORD then
          local record = MAGIC .. tostring(#fingerprint) .. "\n" .. fingerprint .. bytecode
          if #record > MAX_RECORD then
            add_event(instance, "cache-write-error", {
              module = module_name, reason = "cache record exceeds the reference limit",
            })
          else
            local written, write_err = atomic_write(artifact, record, cache_dir)
            if written then
              add_event(instance, "cache-write", { module = module_name, path = artifact })
            else
              add_event(instance, "cache-write-error", { module = module_name, reason = write_err })
            end
          end
        else
          add_event(instance, "cache-write-error", { module = module_name, reason = "bytecode dump failed or exceeded limit" })
        end
      end
      return chunk(...)
    end, source_path
  end

  instance.searcher = searcher
  return instance
end

return M
