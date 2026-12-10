-- Inspect an already-loaded LuaRocks loader in a trusted Lua process.
-- Registration and identification do not load LuaRocks or invoke its loader.

local rawget_value, same_value = rawget, rawequal
local rawset_value = rawset
local type_value = type
local protected_call = pcall
local globals = _G
local string_find = string.find
local string_gmatch = string.gmatch
local string_match = string.match
local string_sub = string.sub
local select_values = select
local debug_table = rawget_value(globals, "debug")
local debug_getupvalue = type_value(debug_table) == "table"
  and rawget_value(debug_table, "getupvalue") or nil

local function pack(...)
  return { n = select_values("#", ...), ... }
end

local function loaded_loader()
  local package_table = rawget_value(globals, "package")
  if type_value(package_table) ~= "table" then return nil end
  local loaded = rawget_value(package_table, "loaded")
  if type_value(loaded) ~= "table" then return nil end
  local loader = rawget_value(loaded, "luarocks.loader")
  if type_value(loader) ~= "table" then return nil end
  return loader
end

local function valid_module(name)
  if type_value(name) ~= "string" or #name < 1 or #name > 255
    or string_sub(name, 1, 1) == "." or string_sub(name, -1) == "."
    or string_find(name, "..", 1, true) ~= nil then
    return false
  end
  for component in string_gmatch(name, "[^.]+") do
    if string_match(component, "^[A-Za-z0-9_%-]+$") == nil then return false end
  end
  return true
end

local function find_upvalue(fn, wanted)
  if type_value(debug_getupvalue) ~= "function" then return nil, false end
  for index = 1, 64 do
    local ok, name, value = protected_call(debug_getupvalue, fn, index)
    if not ok then return nil, false end
    if name == nil then return nil, false end
    if name == wanted then return value, true end
  end
  return nil, false
end

local function identify()
  local loader = loaded_loader()
  return loader ~= nil and type_value(rawget_value(loader, "which")) == "function"
end

local function inspect(input)
  local module = type_value(input) == "table" and rawget_value(input, "module") or nil
  if not valid_module(module) then
    return { status = "invalid-module", evidence_source = "luarocks.loader.which" }
  end

  local loader = loaded_loader()
  local which = loader and rawget_value(loader, "which") or nil
  if type_value(which) ~= "function" then
    return { status = "loader-unavailable", module = module }
  end

  local ok, file, rock, version, kind = protected_call(which, module, "l")
  if not ok then
    return {
      status = "loader-error",
      module = module,
      error_type = type_value(file),
      evidence_source = "luarocks.loader.which",
    }
  end
  if type_value(file) ~= "string" or file == "" then
    return {
      status = "not-found",
      module = module,
      evidence_source = "luarocks.loader.which",
    }
  end
  if #file > 4096 or (rock ~= nil and type_value(rock) ~= "string")
    or (version ~= nil and type_value(version) ~= "string")
    or (kind ~= nil and type_value(kind) ~= "string") then
    return { status = "invalid-loader-result", module = module }
  end

  return {
    status = "candidate",
    module = module,
    file = file,
    rock = rock,
    version = version,
    loader_kind = kind,
    evidence_source = "luarocks.loader.which",
  }
end

local function trace_require(diagnostics, module, options)
  if type_value(options) ~= "table"
    or rawget_value(options, "allow_execution") ~= true then
    return nil, "LuaRocks tracing requires allow_execution = true"
  end
  if not valid_module(module) then return nil, "invalid module name" end
  if type_value(diagnostics) ~= "table"
    or type_value(rawget_value(diagnostics, "enable_load_trace")) ~= "function"
    or type_value(rawget_value(diagnostics, "disable_trace")) ~= "function" then
    return nil, "diagnostics load-trace API is unavailable"
  end

  local loader = loaded_loader()
  local original = loader and rawget_value(loader, "luarocks_loader") or nil
  if type_value(original) ~= "function" then
    return nil, "LuaRocks searcher is unavailable"
  end
  local delegate, has_delegate = find_upvalue(original, "call_other_loaders")
  if not has_delegate or type_value(delegate) ~= "function" then
    return nil, "LuaRocks searcher delegation could not be verified"
  end
  local captured_searchers, has_searchers = find_upvalue(delegate, "loaders")
  if not has_searchers or type_value(captured_searchers) ~= "table" then
    return nil, "LuaRocks searcher table could not be verified"
  end
  local package_table = rawget_value(globals, "package")
  if type_value(package_table) ~= "table" then
    return nil, "package table is unavailable"
  end
  local field = rawget_value(package_table, "searchers") ~= nil and "searchers" or "loaders"
  local searchers = rawget_value(package_table, field)
  if type_value(searchers) ~= "table" then
    return nil, "package searcher table is unavailable"
  end
  if not same_value(captured_searchers, searchers) then
    return nil, "LuaRocks uses a different searcher table; tracing cannot preserve its identity check"
  end
  local owns_loader = false
  for slot = 1, 64 do
    local ok, key, value = protected_call(debug_getupvalue, delegate, slot)
    if not ok or key == nil then break end
    if same_value(value, loader) then owns_loader = true; break end
  end
  if not owns_loader then return nil, "LuaRocks delegation uses a different loader record" end
  local index
  for current = 1, 4096 do
    local searcher = rawget_value(searchers, current)
    if searcher == nil then break end
    if same_value(searcher, original) then
      if index ~= nil then return nil, "LuaRocks searcher occurs more than once" end
      index = current
    end
    if current == 4096 and rawget_value(searchers, current + 1) ~= nil then
      return nil, "LuaRocks searcher sequence exceeds the identity inspection limit"
    end
  end
  if index == nil then
    return nil, "LuaRocks searcher is not reachable in the ordered searcher sequence"
  end

  local start_call = pack(protected_call(
    rawget_value(diagnostics, "enable_load_trace"), options))
  if not start_call[1] then
    return nil, "could not enable trace: " .. type_value(start_call[2])
  end
  if start_call[2] == nil then
    return nil, "could not enable trace: " .. type_value(start_call[3])
  end
  local wrapper = rawget_value(searchers, index)
  if type_value(wrapper) ~= "function" or wrapper == original
    or rawget_value(loader, "luarocks_loader") ~= original then
    protected_call(rawget_value(diagnostics, "disable_trace"))
    return nil, "LuaRocks searcher could not be wrapped within the trace limits"
  end

  -- LuaRocks excludes its own searcher by comparing this public field with
  -- entries in the shared searcher table. Keep that identity check valid while
  -- Require Lens wraps the table entry.
  rawset_value(loader, "luarocks_loader", wrapper)
  local require_function = rawget_value(globals, "require")
  if type_value(require_function) ~= "function" then
    protected_call(rawget_value(diagnostics, "disable_trace"))
    if rawget_value(searchers, index) ~= wrapper then
      rawset_value(loader, "luarocks_loader", original)
    end
    return nil, "require function is unavailable"
  end
  local call = pack(protected_call(require_function, module))
  local ok = call[1]
  local results = { n = call.n - 1 }
  for value_index = 2, call.n do
    results[value_index - 1] = call[value_index]
  end

  local stopped, report = protected_call(rawget_value(diagnostics, "disable_trace"))
  local restored = false
  if stopped and type_value(report) == "table" and report.active == false
    and rawget_value(searchers, index) ~= wrapper
    and rawget_value(loader, "luarocks_loader") == wrapper then
    rawset_value(loader, "luarocks_loader", original)
    restored = true
  end
  if not stopped then
    return nil, "could not disable trace: " .. type_value(report)
  end
  if not restored then
    return nil, "trace ended, but LuaRocks searcher identity changed; inspect and restore it manually"
  end
  if not ok then return false, results, report, true end
  return true, results, report, true
end

return {
  api_version = 1,
  id = "luarocks-loader-live",
  label = "LuaRocks loader inspection",
  semantics = {
    selection = "Calls the already-loaded luarocks.loader.which(module, 'l') API.",
    evidence = "Reports LuaRocks manifest selection; it does not invoke the selected module loader.",
  },
  limitations = {
    "The adapter does not load LuaRocks or read its configuration during registration or identification.",
    "Inspection is an authorized in-process callback and may read LuaRocks tree manifests.",
    "A manifest candidate does not prove that searcher precedence permits or require successfully loads it.",
    "The selected file path may identify a private tree and should be reviewed before sharing.",
  },
  identify = identify,
  inspect = inspect,
  trace_require = trace_require,
}
