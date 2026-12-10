-- Executed only by the supervised launcher, never by static inspection.
local api = dofile(arg[1])
local mode, startup, name, redact = arg[2], arg[3], arg[4], arg[5] == "yes"
local cwd, output_path, rocks_path = arg[6], arg[7], arg[8]
local rawget, globals, next, starts, matches = rawget, _G, next, string.sub, string.match
local open, quit, run_file = io.open, os.exit, dofile
local call, value_type, encode, select_values = pcall, type, api.encode_json, select
local context = { environment = {}, cwd = cwd }
for _, field in ipairs({ "LUA_PATH", "LUA_CPATH" }) do
  context.environment[field] = os.getenv(field) or false
  for minor = 1, 5 do
    local key = field .. "_5_" .. minor
    context.environment[key] = os.getenv(key) or false
  end
end

if startup ~= "" then
  arg = { [0] = startup }
  if not call(run_file, startup) then quit(21) end
  -- Startup code may have changed both. Do not report stale caller context.
  context = nil
else
  arg = { [0] = "require-lens" }
end

local function keep(rows, fields)
  for i = 1, #rows do
    local row = rows[i]
    for k in next, row do
      if not fields[k] then row[k] = nil end
    end
  end
  return rows
end
local options = { event_limit = 1024, depth_limit = 32, searcher_limit = 256 }
local report, data
if mode == "snapshot" or mode == "doctor" then
  if redact then context = nil end
  report = api.snapshot_context(context, { entry_limit = 1024 })
  if report and redact and mode == "snapshot" then
    report = api.redact_snapshot(report)
    if report then
      -- Keep presence and type evidence, not values supplied by the application.
      local runtime, pkg = report.runtime, report.package
      if runtime.version and not matches(runtime.version, "^Lua 5%.[1-5]$") then
        runtime.version = "<runtime>"
      end
      if runtime.implementation then
        runtime.implementation = starts(runtime.implementation, 1, 7) == "LuaJIT "
          and "LuaJIT <redacted>" or "<runtime>"
      end
      if pkg.path then pkg.path = "<redacted>" end
      if pkg.cpath then pkg.cpath = "<redacted>" end
      if pkg.config then pkg.config = "<redacted>" end
      for i = #report.adapters, 1, -1 do report.adapters[i] = nil end
      report.limitations[#report.limitations + 1] =
        "This export omits path, environment, adapter and module identities; compare the private originals."
    end
  end
  if report then data = api.encode_snapshot(report) end
elseif mode == "probe-searchers" then
  local probe = api.probe_searchers(name, options)
  if probe then
    report = {
      schema_version = 1, operation = mode, startup = startup ~= "",
      module = redact and "<module>" or name, redacted = redact,
      outcome = probe.outcome, field = probe.searchers_field,
      searchers = keep(probe.searchers, {
        index = true, outcome = true, return_count = true, return_type = true,
        loader_data_type = true, error_type = true, value_type = true,
      }), selected = probe.selected_searcher,
      searchers_truncated = probe.searchers_truncated == true,
      loaded_type = probe.loaded_value_type,
    }
    data = encode(report)
  end
elseif mode == "trace-load" then
  local state = api.inspect("luarocks.loader", { include_registry = true })
  if not state then quit(22) end
  local registry = state.registry.loaded
  local rocks_present = state.loaded.truthy or (registry and registry.truthy)
  local ok, count, first_type, trace, clock
  if rocks_present then
    if registry and registry.same_public_table == false then quit(24) end
    local found, rocks = call(run_file, rocks_path)
    if not found or value_type(rocks) ~= "table" then quit(24) end
    options.allow_execution = true
    local values, restored
    ok, values, trace, restored = rocks.trace_require(api, name, options)
    if ok == nil or not restored then quit(24) end
    count, first_type = values.n, value_type(values[1])
    clock = trace.events[1].timing_clock
  else
    local metadata = api.enable_load_trace(options)
    if not metadata then quit(22) end
    local function classify(result, ...)
      return result, select_values("#", ...), value_type((...))
    end
    ok, count, first_type = classify(call(rawget(globals, "require"), name))
    trace = api.disable_trace()
    clock = metadata.timing_clock
  end
  if trace then
    keep(trace.events, {
      kind = true, sequence = true, depth = true, module = true, module_truncated = true,
      module_invalid_utf8 = true, searcher = true, searchers = true, timing_clock = true,
      mode = true, outcome = true, error_type = true, return_type = true, result_type = true,
      return_count = true, result_count = true, argument_count = true, argument_types = true,
      argument_types_truncated = true, return_types = true, return_types_truncated = true,
      result_types = true, result_types_truncated = true, duration_seconds = true,
      duration_available = true, duration_clock = true,
    })
    if redact then
      for i = 1, #trace.events do
        if trace.events[i].module then trace.events[i].module = "<module>" end
      end
    end
    report = {
      schema_version = 1, operation = mode, startup = startup ~= "",
      module = redact and "<module>" or name, redacted = redact,
      outcome = ok and "returned" or "raised", events = trace.events,
      event_limit = options.event_limit, depth_limit = options.depth_limit,
      truncated = trace.truncated, restored_slots = trace.restored, changed_slots = trace.changed,
      searcher_table_replaced = trace.searcher_table_replaced,
      package_table_replaced = trace.package_table_replaced,
      timing_clock = clock,
    }
    if ok then
      report.return_count, report.first_return_type = count, first_type
    else
      report.error_type = first_type
    end
    data = encode(report)
  end
end
if not data then quit(22) end
local output = open(output_path, "wb")
if not output or not output:write(data) or not output:close() then quit(23) end
