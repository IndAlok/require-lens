return function(T, eq)
  local diagnostics = dofile(arg[1] .. "/src/diagnostics.lua")
  local module_name = "__require_lens_diagnostics_test"

  local function with_package(fn, extra_names)
    local package_table = package
    local field = diagnostics.describe_searchers().field
    local searchers = rawget(package_table, field)
    local length = #searchers
    local original = {}
    for index = 1, length do original[index] = rawget(searchers, index) end
    local loaded = rawget(package_table, "loaded")
    local preload = rawget(package_table, "preload")
    local names = { module_name }
    for _, name in ipairs(extra_names or {}) do names[#names + 1] = name end
    local prior = {}
    for _, name in ipairs(names) do
      prior[name] = { loaded = rawget(loaded, name), preload = rawget(preload, name) }
    end

    local ok, result = pcall(fn, {
      package = package_table,
      field = field,
      searchers = searchers,
      loaded = loaded,
      preload = preload,
    })

    diagnostics.disable_trace()
    rawset(_G, "package", package_table)
    rawset(package_table, field, searchers)
    for index = 1, length do rawset(searchers, index, original[index]) end
    for _, name in ipairs(names) do
      rawset(loaded, name, prior[name].loaded)
      rawset(preload, name, prior[name].preload)
    end
    if not ok then error(result, 0) end
    return result
  end

  local function has_event(events, wanted)
    for _, item in ipairs(events) do
      if item.kind == wanted then return true end
    end
    return false
  end

  T.test("U17 snapshot reads package state without invoking callbacks", function()
    with_package(function(ctx)
      local searcher_calls, preload_calls = 0, 0
      rawset(ctx.loaded, module_name, { secret = "not copied" })
      rawset(ctx.preload, module_name, function()
        preload_calls = preload_calls + 1
      end)
      rawset(ctx.searchers, 1, function()
        searcher_calls = searcher_calls + 1
      end)

      local before = {
        path = rawget(ctx.package, "path"),
        cpath = rawget(ctx.package, "cpath"),
        loaded = rawget(ctx.package, "loaded"),
        preload = rawget(ctx.package, "preload"),
        searchers = rawget(ctx.package, ctx.field),
      }
      local report = diagnostics.snapshot({ entry_limit = 100000 })
      eq(report.schema_version, 1)
      eq(report.observation, "cooperative-live")
      eq(report.package.available, true)
      eq(report.package.searchers.field, ctx.field)
      eq(report.package.searchers.entries[1].value_type, "function")
      eq(searcher_calls, 0)
      eq(preload_calls, 0)
      eq(rawget(ctx.package, "path"), before.path)
      eq(rawget(ctx.package, "cpath"), before.cpath)
      eq(rawget(ctx.package, "loaded"), before.loaded)
      eq(rawget(ctx.package, "preload"), before.preload)
      eq(rawget(ctx.package, ctx.field), before.searchers)

      local function has_name(entries)
        for _, item in ipairs(entries) do
          if item.name == module_name then return item end
        end
      end
      local loaded_entry = has_name(report.package.loaded)
      local preload_entry = has_name(report.package.preload)
      eq(loaded_entry.value_type, "table")
      eq(loaded_entry.truthy, true)
      eq(preload_entry.value_type, "function")
      eq(preload_entry.truthy, true)
    end)
  end)

  T.test("U18 explicit searcher probe stops at a loader", function()
    with_package(function(ctx)
      local searcher_calls, loader_calls = 0, 0
      rawset(ctx.loaded, module_name, nil)
      rawset(ctx.searchers, 1, function()
        searcher_calls = searcher_calls + 1
        return function()
          loader_calls = loader_calls + 1
        end, nil, "trailing-data"
      end)
      local report = diagnostics.probe_searchers(module_name)
      eq(report.outcome, "loader-selected")
      eq(report.selected_searcher, 1)
      eq(report.searchers[1].return_count, 3)
      eq(report.searchers[1].loader_data_type, "nil")
      eq(searcher_calls, 1)
      eq(loader_calls, 0)
    end)
  end)

  T.test("U19 full load trace delegates to require and restores searchers", function()
    with_package(function(ctx)
      local searcher_calls, loader_calls, loader_arguments = 0, 0, 0
      rawset(ctx.loaded, module_name, nil)
      rawset(ctx.searchers, 1, function()
        searcher_calls = searcher_calls + 1
        return function(...)
          loader_calls = loader_calls + 1
          loader_arguments = select("#", ...)
          rawset(ctx.loaded, module_name, "diagnostic-loaded")
          return "diagnostic-loaded"
        end, "loader-data"
      end)
      local trace = assert(diagnostics.enable_load_trace())
      eq(trace.active, true)
      local nested, err = diagnostics.enable_searcher_trace()
      eq(nested, nil)
      assert(type(err) == "string")
      eq(require(module_name), "diagnostic-loaded")
      eq(searcher_calls, 1)
      eq(loader_calls, 1)
      assert(loader_arguments == 1 or loader_arguments == 2)
      local report = diagnostics.disable_trace()
      eq(report.active, false)
      eq(report.changed, 0)
      assert(report.restored >= 1)
      eq(rawget(ctx.searchers, 1) == nil, false)
      assert(has_event(report.events, "searcher-start"))
      assert(has_event(report.events, "searcher-result"))
      assert(has_event(report.events, "loader-start"))
      assert(has_event(report.events, "loader-finish"))
      eq(trace.timing_clock, "process-cpu")
      local timed_searcher, timed_loader
      for _, item in ipairs(report.events) do
        if item.kind == "searcher-result" and item.module == module_name then
          timed_searcher = item
        elseif item.kind == "loader-finish" and item.module == module_name then
          timed_loader = item
        end
      end
      assert(timed_searcher ~= nil and timed_loader ~= nil)
      eq(timed_searcher.duration_available, true)
      eq(timed_searcher.duration_clock, "process-cpu")
      assert(type(timed_searcher.duration_seconds) == "number"
        and timed_searcher.duration_seconds >= 0)
      eq(timed_loader.duration_available, true)
      eq(timed_loader.duration_clock, "process-cpu")
      assert(type(timed_loader.duration_seconds) == "number"
        and timed_loader.duration_seconds >= 0)
    end)
  end)

  T.test("U20 trace preserves nil values and reports loader errors", function()
    with_package(function(ctx)
      rawset(ctx.loaded, module_name, nil)
      rawset(ctx.searchers, 1, function()
        return function()
          return nil, "middle", nil
        end, nil, "searcher-tail"
      end)
      assert(diagnostics.enable_load_trace())
      local loader, data, tail = ctx.searchers[1](module_name)
      eq(type(loader), "function")
      eq(data, nil)
      eq(tail, "searcher-tail")
      local function pack(...)
        return { n = select("#", ...), ... }
      end
      local result = pack(loader(module_name, data, tail))
      eq(result.n, 3)
      eq(result[1], nil)
      eq(result[2], "middle")
      eq(result[3], nil)
      local events = diagnostics.events()
      local observed_count
      for _, item in ipairs(events) do
        if item.kind == "loader-finish" then observed_count = item.result_count end
      end
      eq(observed_count, 3)
      diagnostics.disable_trace()

      rawset(ctx.loaded, module_name, nil)
      rawset(ctx.searchers, 1, function() error("expected searcher failure") end)
      assert(diagnostics.enable_searcher_trace({ include_messages = true }))
      local ok = pcall(require, module_name)
      eq(ok, false)
      local report = diagnostics.disable_trace()
      assert(has_event(report.events, "searcher-error"))
    end)
  end)

  T.test("U21 trace restoration does not overwrite changed searchers", function()
    with_package(function(ctx)
      local replacement = function() return "changed during trace" end
      assert(diagnostics.enable_searcher_trace())
      rawset(ctx.searchers, 1, replacement)
      local report = diagnostics.disable_trace()
      assert(report.changed >= 1)
      eq(rawget(ctx.searchers, 1), replacement)
      eq(report.searcher_table_replaced, false)
      eq(report.package_table_replaced, false)
    end)
  end)

  T.test("U23 snapshot and trace budgets resist unbounded and non-finite options", function()
    with_package(function(ctx)
      local report = diagnostics.snapshot({ entry_limit = math.huge })
      eq(report.limits.entry_limit, 4096)
      report = diagnostics.snapshot({ entry_limit = 1e300 })
      eq(report.limits.entry_limit, 100000)
      report = diagnostics.snapshot({ entry_limit = 0 / 0 })
      eq(report.limits.entry_limit, 4096)

      local callback_count = 0
      local string_metatable = getmetatable("")
      local original_index = string_metatable.__index
      string_metatable.__index = function(value, key)
        if key == "sub" then callback_count = callback_count + 1 end
        if type(original_index) == "table" then return original_index[key] end
        return original_index(value, key)
      end
      local ok, snapshot = pcall(diagnostics.snapshot)
      string_metatable.__index = original_index
      assert(ok, snapshot)
      eq(callback_count, 0)

      rawset(ctx.searchers, 1, function() return nil end)
      local trace = assert(diagnostics.enable_searcher_trace({
        event_limit = math.huge, depth_limit = math.huge, searcher_limit = math.huge,
      }))
      eq(trace.event_limit, 4096)
      eq(trace.depth_limit, 64)
      eq(trace.limited_searchers, false)
      ctx.searchers[1](string.rep("x", 5000))
      local events = diagnostics.events()
      local truncated_module = false
      for _, item in ipairs(events) do
        if item.kind == "searcher-start" then
          eq(#item.module, 4096)
          eq(item.module_truncated, true)
          truncated_module = true
        end
      end
      eq(truncated_module, true)
      diagnostics.disable_trace()

      assert(diagnostics.enable_searcher_trace({ event_limit = 1e300, depth_limit = 1e300 }))
      eq(diagnostics.trace_status().event_limit, 100000)
      eq(diagnostics.trace_status().depth_limit, 1024)
      diagnostics.disable_trace()

      rawset(ctx.searchers, 1, function() return nil end)
      assert(diagnostics.enable_searcher_trace({ event_limit = 1 }))
      ctx.searchers[1](module_name)
      local status = diagnostics.trace_status()
      eq(#status.events, 1)
      eq(status.truncated, true)
      diagnostics.disable_trace()
    end)
  end)

  T.test("U45 snapshots bound public strings, names, and raw table scans", function()
    local package_table = rawget(_G, "package")
    local original_path = rawget(package_table, "path")
    local original_loaded = rawget(package_table, "loaded")
    local original_version = rawget(_G, "_VERSION")
    local ok, err = pcall(function()
      local loaded = { "not a module key", "still not a module key", "third key" }
      rawset(package_table, "loaded", loaded)
      rawset(package_table, "path", string.rep("p", 65537))
      local report = diagnostics.snapshot({ entry_limit = 2 })
      eq(#report.package.path, 65536)
      eq(report.package.path_truncated, true)
      eq(report.limits.loaded_truncated, true)
      eq(report.limits.truncated, true)

      loaded = {}
      loaded[string.rep("k", 4097)] = true
      rawset(package_table, "loaded", loaded)
      report = diagnostics.snapshot({ entry_limit = 10 })
      eq(#report.package.loaded, 0)
      eq(report.limits.loaded_truncated, true)
      eq(report.limits.truncated, true)

      loaded = {}
      for index = 1, 257 do
        local suffix = tostring(index)
        loaded[string.rep("n", 4096 - #suffix) .. suffix] = true
      end
      rawset(package_table, "loaded", loaded)
      report = diagnostics.snapshot({ entry_limit = 1000 })
      eq(#report.package.loaded, 256)
      eq(report.limits.loaded_truncated, true)

      rawset(package_table, "path", original_path)
      rawset(package_table, "loaded", {})
      rawset(_G, "_VERSION", { secret = "not serialized" })
      report = diagnostics.snapshot({ entry_limit = 10 })
      eq(report.runtime.version_type, "table")
      eq(report.runtime.version, nil)
      eq(report.limits.truncated, false)

      rawset(_G, "_VERSION", string.rep("v", 257))
      report = diagnostics.snapshot({ entry_limit = 10 })
      eq(#report.runtime.version, 256)
      eq(report.runtime.version_truncated, true)
      eq(report.limits.truncated, true)
    end)
    rawset(package_table, "path", original_path)
    rawset(package_table, "loaded", original_loaded)
    rawset(_G, "_VERSION", original_version)
    assert(ok, err)
  end)

  T.test("U47 snapshot comparison reports bounded and stable package changes", function()
    local special_name = module_name .. "/nested~value"
    with_package(function(ctx)
      local original_path = rawget(ctx.package, "path")
      rawset(ctx.loaded, module_name, nil)
      rawset(ctx.loaded, special_name, nil)
      local before = diagnostics.snapshot()
      rawset(ctx.package, "path", original_path .. ":/tmp/require-lens-compare")
      rawset(ctx.loaded, module_name, false)
      rawset(ctx.loaded, special_name, false)
      local after = diagnostics.snapshot()

      local report = assert(diagnostics.compare_snapshots(before, after, {
        include_values = true,
      }))
      eq(report.operation, "compare-snapshots")
      eq(report.outcome, "different")
      local path_change, loaded_change, escaped_name_change
      for _, item in ipairs(report.changes) do
        if item.path == "/package/path" then path_change = item end
        if item.path == "/package/loaded/" .. module_name then loaded_change = item end
        if item.path == "/package/loaded/" .. module_name .. "~1nested~0value" then
          escaped_name_change = item
        end
      end
      assert(path_change ~= nil)
      eq(path_change.before, original_path)
      eq(path_change.after, original_path .. ":/tmp/require-lens-compare")
      assert(loaded_change ~= nil)
      eq(loaded_change.state, "added")
      eq(loaded_change.value_type, "boolean")
      eq(loaded_change.truthy, false)
      assert(escaped_name_change ~= nil)
      eq(escaped_name_change.truthy, false)

      local private_by_default = assert(diagnostics.compare_snapshots(before, after))
      for _, item in ipairs(private_by_default.changes) do
        if item.path == "/package/path" then
          eq(item.before, nil)
          eq(item.after, nil)
          assert(item.before_length > 0 and item.after_length > 0)
        end
      end

      local limited = assert(diagnostics.compare_snapshots(before, after, {
        change_limit = 1,
      }))
      eq(limited.outcome, "incomplete")
      eq(limited.truncated, true)
      local entries_limited = assert(diagnostics.compare_snapshots(before, after, {
        entry_limit = 1,
      }))
      eq(entries_limited.outcome, "incomplete")
      eq(entries_limited.truncated, true)
      local identical = assert(diagnostics.compare_snapshots(after, after))
      eq(identical.outcome, "identical")

      rawset(ctx.package, "path", original_path .. string.rep("x", 4097))
      local long_value = diagnostics.snapshot()
      local bounded_values = assert(diagnostics.compare_snapshots(after, long_value, {
        include_values = true,
      }))
      local bounded_path
      for _, item in ipairs(bounded_values.changes) do
        if item.path == "/package/path" then bounded_path = item end
      end
      assert(bounded_path ~= nil)
      eq(#bounded_path.after, 4096)
      eq(bounded_path.after_truncated, true)

      local unavailable_a = diagnostics.snapshot()
      unavailable_a.package = { available = false }
      local unavailable_b = diagnostics.snapshot()
      unavailable_b.package = { available = false }
      local same_unavailable = assert(diagnostics.compare_snapshots(
        unavailable_a, unavailable_b))
      eq(same_unavailable.outcome, "identical")
      local availability_changed = assert(diagnostics.compare_snapshots(
        unavailable_a, after))
      eq(availability_changed.outcome, "incomplete")
      eq(availability_changed.truncated, true)

      local malformed = diagnostics.snapshot()
      local entries = malformed.package.searchers.entries
      malformed.package.searchers.entries = {
        [1] = entries[1], [3] = { index = 3, value_type = "function" },
      }
      local incomplete = assert(diagnostics.compare_snapshots(after, malformed))
      eq(incomplete.outcome, "incomplete")
      eq(incomplete.truncated, true)

      local malformed_names = diagnostics.snapshot()
      malformed_names.package.loaded = {
        { name = module_name, value_type = "boolean", truthy = false },
        ["unexpected"] = { name = special_name, value_type = "boolean", truthy = false },
      }
      local names_incomplete = assert(diagnostics.compare_snapshots(after, malformed_names))
      eq(names_incomplete.outcome, "incomplete")
      eq(names_incomplete.truncated, true)

      local metamethod_calls = 0
      local invalid = setmetatable({}, {
        __index = function() metamethod_calls = metamethod_calls + 1 end,
      })
      local rejected = diagnostics.compare_snapshots(invalid, after)
      eq(rejected, nil)
      eq(metamethod_calls, 0)
      rawset(ctx.package, "path", original_path)
    end, { special_name })
  end)

  T.test("U24 full trace records nested require calls", function()
    local outer_name = module_name .. ".outer"
    local inner_name = module_name .. ".inner"
    with_package(function(ctx)
      rawset(ctx.loaded, outer_name, nil)
      rawset(ctx.loaded, inner_name, nil)
      rawset(ctx.searchers, 1, function(name)
        if name == outer_name then
          return function()
            local value = "outer:" .. require(inner_name)
            rawset(ctx.loaded, outer_name, value)
            return value
          end
        elseif name == inner_name then
          return function()
            rawset(ctx.loaded, inner_name, "inner")
            return "inner"
          end
        end
      end)
      assert(diagnostics.enable_load_trace())
      eq(require(outer_name), "outer:inner")
      local report = diagnostics.disable_trace()
      local outer_start, inner_start, inner_loader = false, false, false
      for _, item in ipairs(report.events) do
        if item.kind == "searcher-start" and item.module == outer_name then
          outer_start = true
        elseif item.kind == "searcher-start" and item.module == inner_name then
          inner_start = true
        elseif item.kind == "loader-start" and item.module == inner_name then
          inner_loader = true
        end
      end
      eq(outer_start, true)
      eq(inner_start, true)
      eq(inner_loader, true)
    end, { outer_name, inner_name })
  end)

  T.test("U26 searcher holes stop at the same slot as require", function()
    local hole_name = module_name .. ".hole"
    with_package(function(ctx)
      local first_calls, tail_calls = 0, 0
      local tail = function()
        tail_calls = tail_calls + 1
        return function() return true end
      end
      rawset(ctx.loaded, hole_name, nil)
      rawset(ctx.searchers, 1, function()
        first_calls = first_calls + 1
        return "first searcher miss"
      end)
      rawset(ctx.searchers, 2, nil)
      rawset(ctx.searchers, 3, tail)

      local info = diagnostics.snapshot().package.searchers
      eq(info.length, 1)
      eq(info.terminated_at, 2)
      eq(info.unreachable_entries, true)
      eq(info.entries[2].is_hole, true)
      eq(info.entries[2].reachable, false)

      local probe = diagnostics.probe_searchers(hole_name)
      eq(probe.outcome, "not-found")
      eq(probe.searchers_available, 1)
      eq(probe.searcher_termination, 2)
      eq(probe.unreachable_searchers, true)
      eq(first_calls, 1)
      eq(tail_calls, 0)

      local trace = assert(diagnostics.enable_searcher_trace())
      eq(trace.unreachable_searchers, true)
      eq(rawget(ctx.searchers, 3), tail)
      local ok = pcall(require, hole_name)
      eq(ok, false)
      local stopped = diagnostics.disable_trace()
      eq(stopped.restored, 1)
      eq(first_calls, 2)
      eq(tail_calls, 0)
    end, { hole_name })
  end)

  T.test("U27 searcher source metadata is optional and bounded", function()
    with_package(function(ctx)
      rawset(ctx.searchers, 1, function() return nil end)
      local basic = diagnostics.snapshot().package.searchers.entries[1]
      eq(basic.function_kind, "unknown")
      eq(basic.source, nil)

      local detailed = diagnostics.snapshot({ include_debug_metadata = true })
        .package.searchers.entries[1]
      eq(detailed.function_kind, "Lua")
      if type(debug) == "table" and type(debug.getinfo) == "function" then
        assert(type(detailed.source) == "string")
        assert(#detailed.source <= 4096)
        assert(detailed.definition_line > 0)
        assert(diagnostics.encode_snapshot(diagnostics.snapshot({
          include_debug_metadata = true,
        })))
      end
    end)
  end)

  T.test("U31 passive snapshot does not invoke replaced debug.getinfo", function()
    local debug_table = rawget(_G, "debug")
    if type(debug_table) ~= "table" then return end
    local original = rawget(debug_table, "getinfo")
    if type(original) ~= "function" then return end

    local calls = 0
    rawset(debug_table, "getinfo", function()
      calls = calls + 1
      return { what = "Lua", source = "private://synthetic", linedefined = 17 }
    end)
    local guarded
    local ok, err = pcall(function()
      guarded = dofile(arg[1] .. "/src/diagnostics.lua")
      local passive = guarded.snapshot()
      eq(passive.package.searchers.entries[1].function_kind, "unknown")
      eq(calls, 0)
      local detailed = guarded.snapshot({ include_debug_metadata = true })
      eq(calls > 0, true)
      eq(detailed.package.searchers.entries[1].function_kind, "Lua")
      eq(detailed.package.searchers.entries[1].source, "private://synthetic")
      eq(detailed.package.searchers.entries[1].definition_line, 17)
    end)
    rawset(debug_table, "getinfo", original)
    assert(ok, err)
  end)

  T.test("U52 trace timing failures do not change searcher or loader behavior", function()
    local loader_error_name = module_name .. ".timing-error"
    local os_table = rawget(_G, "os")
    local original_clock = rawget(os_table, "clock")
    local clock_calls = 0
    rawset(os_table, "clock", function()
      clock_calls = clock_calls + 1
      error("synthetic timing failure")
    end)
    local unclocked = dofile(arg[1] .. "/src/diagnostics.lua")
    rawset(os_table, "clock", original_clock)

    with_package(function(ctx)
      rawset(ctx.loaded, module_name, nil)
      local loader_error = {}
      rawset(ctx.searchers, 1, function(name)
        if name == loader_error_name then
          return function() error(loader_error, 0) end
        end
        return function()
          rawset(ctx.loaded, module_name, "timing-still-loaded")
          return "timing-still-loaded"
        end
      end)
      local trace = assert(unclocked.enable_load_trace())
      eq(trace.timing_clock, "process-cpu")
      eq(require(module_name), "timing-still-loaded")
      local report = unclocked.disable_trace()
      local searcher_result, loader_finish
      for _, item in ipairs(report.events) do
        if item.kind == "searcher-result" and item.module == module_name then
          searcher_result = item
        elseif item.kind == "loader-finish" and item.module == module_name then
          loader_finish = item
        end
      end
      assert(searcher_result ~= nil and loader_finish ~= nil)
      eq(searcher_result.duration_available, false)
      eq(searcher_result.duration_clock, "unavailable")
      eq(loader_finish.duration_available, false)
      eq(loader_finish.duration_clock, "unavailable")
      assert(clock_calls >= 2)
      assert(unclocked.enable_load_trace())
      local ok, failure = pcall(require, loader_error_name)
      eq(ok, false)
      eq(failure, loader_error)
      local error_report = unclocked.disable_trace()
      local loader_error_event
      for _, item in ipairs(error_report.events) do
        if item.kind == "loader-error" and item.module == loader_error_name then
          loader_error_event = item
        end
      end
      assert(loader_error_event ~= nil)
      eq(loader_error_event.error_type, "table")
      eq(loader_error_event.duration_available, false)
      eq(loader_error_event.error_message, nil)
    end, { module_name, loader_error_name })
  end)

  T.test("U32 adapter registration and listing are passive and bounded", function()
    local callback_calls = 0
    local semantics = { selection = "searcher order is application-defined" }
    local adapter = setmetatable({
      api_version = 1,
      id = "unit-adapter",
      label = "Unit test adapter",
      semantics = semantics,
      limitations = { "test evidence only" },
      identify = function(input)
        callback_calls = callback_calls + 1
        return type(input) == "table" and rawget(input, "recognized") == true
      end,
      inspect = function(input)
        callback_calls = callback_calls + 1
        return { module = rawget(input, "module"), evidence = "caller-supplied" }
      end,
    }, { __index = function() error("adapter __index must not run") end })

    local registered = assert(diagnostics.register_adapter(adapter))
    eq(registered.id, "unit-adapter")
    eq(registered.api_version, 1)
    local duplicate, duplicate_err = diagnostics.register_adapter(adapter)
    eq(duplicate, nil)
    assert(duplicate_err:find("already registered", 1, true) ~= nil)
    local mismatch, mismatch_err = diagnostics.register_adapter({
      api_version = 99, id = "unit-version", label = "bad", identify = function() end,
    })
    eq(mismatch, nil)
    assert(mismatch_err:find("unsupported", 1, true) ~= nil)

    semantics.selection = "caller mutation after registration"
    local listed = diagnostics.adapters()
    local found
    for _, item in ipairs(listed) do
      if item.id == "unit-adapter" then found = item end
    end
    assert(found ~= nil)
    eq(found.semantics.selection, "searcher order is application-defined")
    found.semantics.selection = "mutation of returned listing"
    local snapshot = diagnostics.snapshot()
    local snapshot_entry
    for _, item in ipairs(snapshot.adapters) do
      if item.id == "unit-adapter" then snapshot_entry = item end
    end
    assert(snapshot_entry ~= nil)
    eq(snapshot_entry.semantics.selection, "searcher order is application-defined")
    eq(callback_calls, 0)

    local denied, denied_err = diagnostics.run_adapter("unit-adapter", "identify", {})
    eq(denied, nil)
    assert(denied_err:find("allow_execution", 1, true) ~= nil)
    eq(callback_calls, 0)
    local identified = assert(diagnostics.run_adapter("unit-adapter", "identify",
      { recognized = true }, { allow_execution = true }))
    eq(identified.outcome, "ok")
    eq(identified.data, true)
    eq(callback_calls, 1)
    local inspected = assert(diagnostics.run_adapter("unit-adapter", "inspect",
      { module = "private.name" }, { allow_execution = true }))
    eq(inspected.data.module, "private.name")
    eq(inspected.data.evidence, "caller-supplied")

    local unregistered = diagnostics.unregister_adapter("unit-adapter")
    eq(unregistered, true)
    eq(diagnostics.unregister_adapter("unit-adapter"), false)
  end)

  T.test("U33 adapter execution returns bounded errors and sanitized results", function()
    local cyclic = {}
    cyclic.self = cyclic
    assert(diagnostics.register_adapter({
      api_version = 1, id = "unit-invalid-result", label = "Invalid result test",
      inspect = function() return cyclic end,
    }))
    local result = assert(diagnostics.run_adapter("unit-invalid-result", "inspect", nil,
      { allow_execution = true }))
    eq(result.outcome, "invalid-adapter-result")
    eq(result.error, "cyclic table")
    assert(diagnostics.unregister_adapter("unit-invalid-result"))

    assert(diagnostics.register_adapter({
      api_version = 1, id = "unit-error", label = "Error test",
      inspect = function() error("private adapter detail") end,
    }))
    result = assert(diagnostics.run_adapter("unit-error", "inspect", nil,
      { allow_execution = true }))
    eq(result.outcome, "adapter-error")
    eq(result.error_message, nil)
    result = assert(diagnostics.run_adapter("unit-error", "inspect", nil,
      { allow_execution = true, include_messages = true }))
    assert(result.error_message:find("private adapter detail", 1, true) ~= nil)
    assert(diagnostics.unregister_adapter("unit-error"))
  end)

  T.test("U34 Fennel example adapter reports only supplied evidence", function()
    local adapter = dofile(arg[1] .. "/examples/adapters/fennel_cache.lua")
    assert(diagnostics.register_adapter(adapter))
    local input = setmetatable({
      searcher_family = "fennel",
      module = "app.view",
      selected_source = "src/app/view.fnl",
      cache = { status = "corrupt", path = "/private/cache/item" },
    }, { __index = function() error("adapter must use supplied raw fields") end })
    local result = assert(diagnostics.run_adapter(adapter.id, "identify", input,
      { allow_execution = true }))
    eq(result.data, true)
    result = assert(diagnostics.run_adapter(adapter.id, "inspect", input,
      { allow_execution = true }))
    eq(result.data.evidence_source, "caller-supplied")
    eq(result.data.cache_status, "corrupt")
    result = assert(diagnostics.run_adapter(adapter.id, "findings", input,
      { allow_execution = true }))
    eq(result.data[1].id, "fennel.cache.corrupt")
    assert(diagnostics.unregister_adapter(adapter.id))
  end)

  T.test("U35 adapter metadata and result enforce aggregate byte budgets", function()
    local oversized_metadata = {}
    for index = 1, 65 do oversized_metadata["field" .. index] = string.rep("m", 1024) end
    local rejected, metadata_err = diagnostics.register_adapter({
      api_version = 1, id = "unit-large-metadata", label = "Large metadata",
      semantics = oversized_metadata, identify = function() return true end,
    })
    eq(rejected, nil)
    assert(metadata_err:find("byte limit", 1, true) ~= nil)

    local oversized_result = {}
    local repeated = string.rep("r", 4096)
    for index = 1, 1025 do oversized_result[index] = repeated end
    assert(diagnostics.register_adapter({
      api_version = 1, id = "unit-large-result", label = "Large result",
      inspect = function() return oversized_result end,
    }))
    local result = assert(diagnostics.run_adapter("unit-large-result", "inspect", nil,
      { allow_execution = true }))
    eq(result.outcome, "invalid-adapter-result")
    eq(result.error, "byte limit exceeded")
    assert(diagnostics.unregister_adapter("unit-large-result"))
  end)

  T.test("U36 adapter results reject mixed and sparse tables", function()
    assert(diagnostics.register_adapter({
      api_version = 1, id = "unit-table-shape", label = "Table shape test",
      inspect = function(input) return input end,
    }))
    local result = assert(diagnostics.run_adapter("unit-table-shape", "inspect",
      { [1] = "one", [3] = "three" }, { allow_execution = true }))
    eq(result.outcome, "invalid-adapter-result")
    eq(result.error, "sparse array")
    result = assert(diagnostics.run_adapter("unit-table-shape", "inspect",
      { item = "object", [1] = "array" }, { allow_execution = true }))
    eq(result.outcome, "invalid-adapter-result")
    eq(result.error, "mixed table key types")
    assert(diagnostics.unregister_adapter("unit-table-shape"))
  end)

  T.test("U37 adapter identifiers and registration count are bounded", function()
    local invalid, invalid_err = diagnostics.register_adapter({
      api_version = 1, id = "-invalid", label = "Invalid id", identify = function() end,
    })
    eq(invalid, nil)
    assert(invalid_err:find("adapter id", 1, true) ~= nil)
    for index = 1, 32 do
      local id = "unit-limit-" .. index
      assert(diagnostics.register_adapter({
        api_version = 1, id = id, label = id, identify = function() return true end,
      }))
    end
    local extra, limit_err = diagnostics.register_adapter({
      api_version = 1, id = "unit-limit-extra", label = "Extra",
      identify = function() return true end,
    })
    eq(extra, nil)
    assert(limit_err:find("limit", 1, true) ~= nil)
    for index = 1, 32 do assert(diagnostics.unregister_adapter("unit-limit-" .. index)) end
  end)

  T.test("U48 JSON codec is deterministic, UTF-8 strict, and round-trips snapshots", function()
    local value = {
      z = "quote: \" slash: \\ control: \001\t\n",
      a = { true, false, -12.5, "snowman: \226\152\131 face: \240\159\152\128" },
    }
    local encoded = assert(diagnostics.encode_json(value))
    eq(encoded:sub(1, 5), '{"a":')
    assert(encoded:find("\\u0001", 1, true) ~= nil)
    local decoded = assert(diagnostics.decode_json(encoded))
    eq(decoded.a[1], true)
    eq(decoded.a[2], false)
    eq(decoded.a[3], -12.5)
    eq(decoded.a[4], value.a[4])
    eq(decoded.z, value.z)
    eq(assert(diagnostics.encode_json(decoded)), encoded)
    if math.type ~= nil and math.type(9007199254740993) == "integer" then
      local large_integer = 9007199254740993
      local integer_json = assert(diagnostics.encode_json(large_integer))
      eq(integer_json, "9007199254740993")
      eq(assert(diagnostics.decode_json(integer_json)), large_integer)
    end
    local empty_array = diagnostics.array()
    eq(assert(diagnostics.encode_json({ empty = empty_array, object = {} })),
      '{"empty":[],"object":{}}')
    empty_array.name = "invalid"
    eq(diagnostics.encode_json(empty_array), nil)

    local escaped = assert(diagnostics.decode_json(
      '{"text":"\\u2603 \\ud83d\\ude00","array":[],"object":{},"null":null}'
    ))
    eq(escaped.text, "\226\152\131 \240\159\152\128")
    eq(assert(diagnostics.encode_json(escaped)),
      '{"array":[],"null":null,"object":{},"text":"\226\152\131 \240\159\152\128"}')

    local snapshot = diagnostics.snapshot()
    local snapshot_json = assert(diagnostics.encode_snapshot(snapshot))
    local decoded_snapshot = assert(diagnostics.decode_snapshot(snapshot_json))
    eq(assert(diagnostics.encode_snapshot(decoded_snapshot)), snapshot_json)
    eq(assert(diagnostics.compare_snapshot_json(snapshot_json, snapshot_json)).outcome,
      "identical")
    local altered = assert(diagnostics.decode_snapshot(snapshot_json))
    altered.package.path = altered.package.path .. ";snapshot-test"
    local altered_json = assert(diagnostics.encode_snapshot(altered))
    eq(assert(diagnostics.compare_snapshot_json(snapshot_json, altered_json)).outcome,
      "different")
    eq(assert(diagnostics.snapshot_json()):sub(1, 1), "{")
  end)

  T.test("U49 JSON codec rejects malformed input and bounded-shape violations", function()
    local invalid = {
      "", "{", "[1,]", "01", "1e", "true false", '{"x":1,"x":2}',
      '"\\ud800"', '"\\udc00"', '"\\x20"',
    }
    for _, text in ipairs(invalid) do
      local value, err = diagnostics.decode_json(text)
      eq(value, nil)
      assert(type(err) == "string")
    end
    local bad_utf8 = diagnostics.decode_json('"' .. string.char(255) .. '"')
    eq(bad_utf8, nil)
    local string_metatable = getmetatable("")
    local original_index, callbacks = string_metatable.__index, 0
    string_metatable.__index = function(_, key)
      callbacks = callbacks + 1
      error("unexpected string metamethod: " .. tostring(key))
    end
    local decode_ok, decoded_escape = pcall(diagnostics.decode_json, '"\\u2603"')
    string_metatable.__index = original_index
    assert(decode_ok, decoded_escape)
    eq(decoded_escape, "\226\152\131")
    eq(callbacks, 0)
    local too_deep = diagnostics.decode_json("[[[[0]]]]", { depth_limit = 2 })
    eq(too_deep, nil)
    local too_many = diagnostics.decode_json("[1,2]", { entry_limit = 1 })
    eq(too_many, nil)
    eq(diagnostics.decode_json('{"x":1}', { node_limit = 1 }), nil)
    local too_large = diagnostics.decode_json('"12345"', { byte_limit = 4 })
    eq(too_large, nil)

    local cycle = {}; cycle.self = cycle
    eq(diagnostics.encode_json(cycle), nil)
    eq(diagnostics.encode_json({ [1] = true, [3] = false }), nil)
    eq(diagnostics.encode_json({ [1] = true, named = false }), nil)
    eq(diagnostics.encode_json(string.char(255)), nil)
    eq(diagnostics.encode_json({ value = math.huge }), nil)
    eq(diagnostics.encode_json({ value = function() end }), nil)
    eq(diagnostics.encode_json({ value = "123456" }, { byte_limit = 5 }), nil)
    eq(diagnostics.encode_json({ child = { value = true } }, { depth_limit = 1 }), nil)
    eq(diagnostics.encode_json({ a = 1, b = 2 }, { entry_limit = 1 }), nil)
  end)

  T.test("U50 snapshot JSON validates shape and preserves JSON null metadata", function()
    local snapshot = diagnostics.snapshot()
    local encoded = assert(diagnostics.encode_snapshot(snapshot))
    local invalid, err = diagnostics.decode_snapshot('{"schema_version":1}')
    eq(invalid, nil)
    assert(err:find("schema v1", 1, true) ~= nil)
    local malformed = diagnostics.snapshot()
    malformed.package.loaded = {}
    eq(diagnostics.encode_snapshot(malformed), nil)
    malformed = diagnostics.snapshot()
    malformed.package.loaded[1] = {
      name = "broken", value_type = "mystery", truthy = true,
    }
    eq(diagnostics.encode_snapshot(malformed), nil)
    local parsed_null = assert(diagnostics.decode_json("null"))
    eq(parsed_null, diagnostics.null)
    assert(diagnostics.register_adapter({
      api_version = 1, id = "unit-json-null", label = "JSON null metadata",
      semantics = { nullable = parsed_null }, identify = function() return false end,
    }))
    snapshot = diagnostics.snapshot()
    encoded = assert(diagnostics.encode_snapshot(snapshot))
    assert(encoded:find('"nullable":null', 1, true) ~= nil)
    local decoded = assert(diagnostics.decode_snapshot(encoded))
    assert(decoded.adapters[1].semantics.nullable ~= nil)
    eq(assert(diagnostics.encode_snapshot(decoded)), encoded)
    assert(diagnostics.unregister_adapter("unit-json-null"))

    snapshot = diagnostics.snapshot()
    snapshot.package.path = string.char(255)
    local invalid_path, path_err = diagnostics.encode_snapshot(snapshot)
    eq(invalid_path, nil)
    assert(path_err:find("UTF-8", 1, true) ~= nil)
    local malformed, malformed_err = diagnostics.compare_snapshot_json(encoded, "not json")
    eq(malformed, nil)
    assert(malformed_err:find("right snapshot", 1, true) ~= nil)
  end)

  T.test("U51 LuaRocks adapter inspects only an already-loaded public API", function()
    with_package(function(ctx)
      local adapter = dofile(arg[1] .. "/examples/adapters/luarocks_loader.lua")
      assert(diagnostics.register_adapter(adapter))
      rawset(ctx.loaded, "luarocks.loader", nil)

      local identified = assert(diagnostics.run_adapter("luarocks-loader-live",
        "identify", {}, { allow_execution = true }))
      eq(identified.data, false)
      local unavailable = assert(diagnostics.run_adapter("luarocks-loader-live",
        "inspect", { module = "lens_fixture" }, { allow_execution = true }))
      eq(unavailable.data.status, "loader-unavailable")

      local calls = 0
      rawset(ctx.loaded, "luarocks.loader", {
        which = function(name, where)
          calls = calls + 1
          eq(name, "lens_fixture")
          eq(where, "l")
          return "/private/rocks/lens_fixture.lua", "fixture-rock", "2.0-1", "l"
        end,
      })
      identified = assert(diagnostics.run_adapter("luarocks-loader-live",
        "identify", {}, { allow_execution = true }))
      eq(identified.data, true)
      eq(calls, 0)

      local denied, denied_error = diagnostics.run_adapter("luarocks-loader-live",
        "inspect", { module = "lens_fixture" })
      eq(denied, nil)
      assert(denied_error:find("allow_execution", 1, true) ~= nil)
      eq(calls, 0)

      local invalid = assert(diagnostics.run_adapter("luarocks-loader-live",
        "inspect", { module = "../outside" }, { allow_execution = true }))
      eq(invalid.data.status, "invalid-module")
      eq(calls, 0)

      local inspected = assert(diagnostics.run_adapter("luarocks-loader-live",
        "inspect", { module = "lens_fixture" }, { allow_execution = true }))
      eq(inspected.data.status, "candidate")
      eq(inspected.data.rock, "fixture-rock")
      eq(inspected.data.version, "2.0-1")
      eq(inspected.data.loader_kind, "l")
      eq(inspected.data.evidence_source, "luarocks.loader.which")
      eq(calls, 1)

      rawset(ctx.loaded, "luarocks.loader", {
        which = function() error({ private = "details" }) end,
      })
      local failed = assert(diagnostics.run_adapter("luarocks-loader-live",
        "inspect", { module = "lens_fixture" }, { allow_execution = true }))
      eq(failed.data.status, "loader-error")
      eq(failed.data.error_type, "table")
      assert(diagnostics.unregister_adapter("luarocks-loader-live"))
    end, { "luarocks.loader" })
  end)

  T.test("U52 LuaRocks trace preserves searcher identity and require results", function()
    local module = "__require_lens_luarocks_trace"
    local failure_module = module .. "_failure"
    with_package(function(ctx)
      local adapter = dofile(arg[1] .. "/examples/adapters/luarocks_loader.lua")
      assert(diagnostics.register_adapter(adapter))
      local nested_searcher = function(name)
        if name == module then
          return function() return "traced-rock" end, "fixture-loader-data"
        elseif name == failure_module then
          return function() error("controlled module failure") end, "bad-loader-data"
        end
      end
      local searcher_calls = 0
      local loaders = ctx.searchers
      local loader_record
      local function call_other_loaders(name)
        for _, searcher in ipairs(loaders) do
          if searcher ~= loader_record.luarocks_loader then
            local candidate, loader_data = searcher(name)
            if type(candidate) == "function" then return candidate, loader_data end
          end
        end
        return "no fixture loader"
      end
      local luarocks_searcher = function(name)
        searcher_calls = searcher_calls + 1
        eq(rawget(loaders, 1), loader_record.luarocks_loader)
        return call_other_loaders(name)
      end
      rawset(ctx.searchers, 1, luarocks_searcher)
      rawset(ctx.searchers, 2, nested_searcher)
      loader_record = {
        which = function() return "/rocks/fixture.lua", "fixture", "1.0-1", "l" end,
        luarocks_loader = luarocks_searcher,
      }
      rawset(ctx.loaded, "luarocks.loader", loader_record)

      local denied, denied_error = adapter.trace_require(diagnostics, module, {})
      eq(denied, nil)
      assert(denied_error:find("allow_execution", 1, true) ~= nil)
      eq(searcher_calls, 0)

      local ok, values, trace, restored = adapter.trace_require(
        diagnostics, module, { allow_execution = true })
      eq(ok, true)
      eq(values[1], "traced-rock")
      assert(values.n == 1 or values.n == 2)
      if values.n == 2 then eq(values[2], "fixture-loader-data") end
      eq(searcher_calls, 1)
      eq(restored, true)
      eq(trace.active, false)
      eq(trace.changed, 0)
      eq(rawget(ctx.searchers, 1), luarocks_searcher)
      eq(rawget(ctx.loaded, "luarocks.loader").luarocks_loader, luarocks_searcher)
      assert(has_event(trace.events, "searcher-result"))
      assert(has_event(trace.events, "loader-finish"))

      local original_require = rawget(_G, "require")
      rawset(_G, "require", function(name)
        eq(name, module)
        return "first", nil, "third", nil
      end)
      local tuple_ok, tuple_values, tuple_trace, tuple_restored =
        adapter.trace_require(diagnostics, module, { allow_execution = true })
      rawset(_G, "require", original_require)
      eq(tuple_ok, true)
      eq(tuple_values.n, 4)
      eq(tuple_values[1], "first")
      eq(tuple_values[2], nil)
      eq(tuple_values[3], "third")
      eq(tuple_values[4], nil)
      eq(tuple_trace.active, false)
      eq(tuple_restored, true)

      local failed, failure_values, failure_trace, failure_restored =
        adapter.trace_require(diagnostics, failure_module, { allow_execution = true })
      eq(failed, false)
      eq(failure_values.n, 1)
      assert(type(failure_values[1]) == "string")
      assert(failure_values[1]:find("controlled module failure", 1, true) ~= nil)
      eq(failure_trace.active, false)
      eq(failure_restored, true)
      eq(rawget(ctx.searchers, 1), luarocks_searcher)

      local function make_detached_searcher()
        local loaders = {}
        local function call_other_loaders(name)
          for _, searcher in ipairs(loaders) do
            if type(searcher) == "function" then return searcher(name) end
          end
        end
        local searcher = function(name) return call_other_loaders(name) end
        loaders[1] = searcher
        return searcher
      end
      local detached_luarocks_searcher = make_detached_searcher()
      rawset(ctx.searchers, 1, detached_luarocks_searcher)
      rawset(ctx.loaded, "luarocks.loader", {
        which = function() return nil end,
        luarocks_loader = detached_luarocks_searcher,
      })
      local refused, refused_error = adapter.trace_require(
        diagnostics, module, { allow_execution = true })
      eq(refused, nil)
      assert(refused_error:find("different searcher table", 1, true) ~= nil,
        tostring(refused_error))
      eq(diagnostics.trace_status().active, false)
      assert(diagnostics.unregister_adapter(adapter.id))
    end, { module, failure_module, "luarocks.loader" })
  end)

  T.test("U53 OpenResty adapter reports raw sparse package state", function()
    local original_package = rawget(_G, "package")
    local original_ngx = rawget(_G, "ngx")
    local original_version = rawget(_G, "_VERSION")
    local original_jit = rawget(_G, "jit")
    local ok, result = pcall(function()
      local function forbidden()
        error("snapshot invoked a table metamethod")
      end
      local trapped = {
        __index = forbidden,
        __pairs = forbidden,
        __tostring = forbidden,
      }
      local loaded = setmetatable({
        false_module = false,
        [string.rep("n", 256)] = true,
        [string.char(255)] = true,
      }, trapped)
      local preload = setmetatable({ safe_preload = function() end }, trapped)
      local searchers = setmetatable({
        [1] = function() end, [3] = "invalid", [65] = "outside-budget",
        [2147483648] = "outside-index-range",
      }, trapped)
      local package_table = setmetatable({
        path = string.rep("x", 65537),
        cpath = "./?.so",
        config = "/;\\n;?;!;-",
        loaded = loaded,
        preload = preload,
        searchers = searchers,
      }, trapped)
      rawset(_G, "package", package_table)
      rawset(_G, "_VERSION", string.char(255))
      rawset(_G, "jit", { version = string.char(255) })
      rawset(_G, "ngx", {
        config = {
          ngx_lua_version = 10000, nginx_version = 1030000,
          subsystem = string.char(255),
        },
      })

      local adapter = dofile(arg[1] .. "/examples/adapters/openresty.lua")
      eq(adapter.identify(), true)
      local snapshot = adapter.snapshot({ max_names = 16 })
      eq(snapshot.status, "ok")
      eq(snapshot.observation, "cooperative-live")
      eq(snapshot.runtime.lua_version, nil)
      eq(snapshot.runtime.jit_version, nil)
      eq(snapshot.runtime.subsystem, nil)
      eq(snapshot.limits.lua_version_invalid_utf8, true)
      eq(snapshot.limits.jit_version_invalid_utf8, true)
      eq(snapshot.limits.subsystem_invalid_utf8, true)
      eq(#snapshot.package.path, 65536)
      eq(snapshot.limits.package_path_truncated, true)
      eq(snapshot.loaded[1].name, "false_module")
      eq(snapshot.loaded[1].truthy, false)
      eq(snapshot.limits.loaded_truncated, true)
      eq(snapshot.limits.loaded_non_utf8_names, 1)
      eq(snapshot.preload[1].name, "safe_preload")
      eq(snapshot.package.searchers.max_index, 64)
      eq(#snapshot.package.searchers.entries, 2)
      eq(snapshot.package.searchers.entries[2].index, 3)
      eq(snapshot.package.searchers.entries[2].value_type, "string")
      eq(snapshot.package.searchers.holes[1], 2)
      eq(snapshot.package.searchers.truncated, true)

      rawset(package_table, "path", string.rep("x", 65535) .. "\195\169")
      local split_character = adapter.snapshot({ max_names = 16 })
      eq(#split_character.package.path, 65535)
      eq(split_character.limits.package_path_truncated, true)
      eq(split_character.limits.package_path_invalid_utf8, false)

      rawset(package_table, "path", string.char(255))
      rawset(package_table, "cpath", string.char(255))
      rawset(package_table, "config", string.char(255))
      local invalid_paths = adapter.snapshot({ max_names = 16 })
      eq(invalid_paths.package.path, nil)
      eq(invalid_paths.package.cpath, nil)
      eq(invalid_paths.package.config, nil)
      eq(invalid_paths.limits.package_path_invalid_utf8, true)
      eq(invalid_paths.limits.package_cpath_invalid_utf8, true)
      eq(invalid_paths.limits.package_config_invalid_utf8, true)
    end)
    rawset(_G, "package", original_package)
    rawset(_G, "ngx", original_ngx)
    rawset(_G, "_VERSION", original_version)
    rawset(_G, "jit", original_jit)
    if not ok then error(result, 0) end
  end)

  T.test("U54 adapter results reject invalid UTF-8 before serialization", function()
    local output = { path = string.char(255) }
    assert(diagnostics.register_adapter({
      api_version = 1,
      id = "unit-invalid-utf8-result",
      label = "Invalid UTF-8 result fixture",
      snapshot = function() return output end,
    }))

    local result = assert(diagnostics.run_adapter("unit-invalid-utf8-result",
      "snapshot", {}, { allow_execution = true }))
    eq(result.outcome, "invalid-adapter-result")
    assert(result.error:find("UTF-8", 1, true) ~= nil)

    output = { [string.char(255)] = true }
    result = assert(diagnostics.run_adapter("unit-invalid-utf8-result",
      "snapshot", {}, { allow_execution = true }))
    eq(result.outcome, "invalid-adapter-result")
    assert(result.error:find("UTF-8", 1, true) ~= nil)
    assert(diagnostics.unregister_adapter("unit-invalid-utf8-result"))
  end)

  T.test("U55 traced invalid byte strings stay JSON-safe without changing callbacks", function()
    local module = string.char(255) .. "trace-module"
    local message = "searcher miss " .. string.char(255)
    with_package(function(ctx)
      local calls = 0
      rawset(ctx.searchers, 1, function(name)
        calls = calls + 1
        eq(name, module)
        return message
      end)

      local probed, probe_error = diagnostics.probe_searchers(module, {
        include_messages = true,
      })
      eq(probed, nil)
      assert(probe_error:find("UTF-8", 1, true) ~= nil)
      eq(calls, 0)

      assert(diagnostics.enable_searcher_trace({ include_messages = true }))
      local traced_searcher = rawget(ctx.searchers, 1)
      local returned = traced_searcher(module)
      eq(returned, message)
      eq(calls, 1)
      local trace = diagnostics.disable_trace()
      assert(has_event(trace.events, "searcher-start"))
      local invalid_module_seen, invalid_message_seen = false, false
      for _, event in ipairs(trace.events) do
        if event.kind == "searcher-start" then
          eq(event.module, nil)
          eq(event.module_invalid_utf8, true)
          invalid_module_seen = true
        elseif event.kind == "searcher-message" then
          eq(event.module, nil)
          eq(event.message, nil)
          eq(event.module_invalid_utf8, true)
          eq(event.message_invalid_utf8, true)
          invalid_message_seen = true
        end
      end
      eq(invalid_module_seen, true)
      eq(invalid_message_seen, true)
      local encoded = assert(diagnostics.encode_json(trace.events))
      assert(encoded:find(module, 1, true) == nil)
      assert(encoded:find(message, 1, true) == nil)
    end, { module })
  end)

  T.test("U56 caller-supplied snapshots are bounded, raw, and version-aware", function()
    local environment = { LUA_PATH = false, LUA_CPATH = false }
    for minor = 1, 5 do
      environment["LUA_PATH_5_" .. minor] = false
      environment["LUA_CPATH_5_" .. minor] = false
    end
    local runtime = diagnostics.snapshot().runtime
    local version = runtime.version
    local rule = runtime.implementation and runtime.implementation:sub(1, 7) == "LuaJIT "
      and "generic-only" or (version == "Lua 5.1" and "generic-only"
        or "versioned-before-generic")
    if rule == "generic-only" then
      environment.LUA_PATH = "/generic/?.lua"
      environment.LUA_CPATH = "/generic/?.so"
    else
      local minor = version:sub(-1)
      environment["LUA_PATH_5_" .. minor] = "/versioned/?.lua"
      environment["LUA_CPATH_5_" .. minor] = "/versioned/?.so"
    end
    local snapshot = assert(diagnostics.snapshot_context({
      cwd = "/private/home/project", environment = environment,
    }))
    eq(snapshot.schema_version, 2)
    eq(snapshot.context.complete, true)
    eq(snapshot.context.working_directory.verified, false)
    eq(snapshot.context.environment.path_rules.rule, rule)
    eq(snapshot.context.environment.path_rules.lua.startup_candidate,
      rule == "generic-only" and "generic-variable" or "versioned-variable")
    local encoded = assert(diagnostics.snapshot_context_json({
      cwd = "/private/home/project", environment = environment,
    }))
    local decoded = assert(diagnostics.decode_snapshot(encoded))
    eq(decoded.schema_version, 2)
    eq(assert(diagnostics.encode_snapshot(decoded)), encoded)

    local partial = assert(diagnostics.snapshot_context({ cwd = "/tmp" }))
    eq(partial.context.complete, false)
    eq(partial.context.environment.complete, false)
    eq(assert(diagnostics.compare_snapshots(snapshot, partial)).outcome, "incomplete")
    local changed_environment = {}
    for key, value in pairs(environment) do changed_environment[key] = value end
    if rule == "generic-only" then
      changed_environment.LUA_PATH = "/changed/?.lua"
    else
      changed_environment["LUA_PATH_5_" .. version:sub(-1)] = "/changed/?.lua"
    end
    local changed = assert(diagnostics.snapshot_context({
      cwd = "/private/home/project", environment = changed_environment,
    }))
    local differences = assert(diagnostics.compare_snapshots(snapshot, changed))
    eq(differences.outcome, "different")
    local context_difference
    for _, item in ipairs(differences.changes) do
      if item.path:find("/context/environment/variables/", 1, true) == 1 then
        context_difference = item
      end
    end
    assert(context_difference ~= nil)
    eq(context_difference.before, nil)
    eq(context_difference.after, nil)

    local other_schema = diagnostics.snapshot()
    eq(diagnostics.compare_snapshots(snapshot, other_schema), nil)
    local calls = 0
    local hostile_environment = setmetatable({ LUA_PATH = false }, {
      __index = function() calls = calls + 1; error("context invoked __index") end,
      __pairs = function() calls = calls + 1; error("context invoked __pairs") end,
    })
    local hostile_context = setmetatable({ cwd = "/tmp", environment = hostile_environment }, {
      __index = function() calls = calls + 1; error("context invoked __index") end,
      __pairs = function() calls = calls + 1; error("context invoked __pairs") end,
    })
    assert(diagnostics.snapshot_context(hostile_context))
    eq(calls, 0)
    local invalid = assert(diagnostics.snapshot_context({
      cwd = string.char(255), environment = { LUA_PATH = string.char(255) },
    }))
    eq(invalid.context.complete, false)
    eq(invalid.context.working_directory.state, "invalid-utf8")
    eq(invalid.context.environment.variables[1].state, "invalid-utf8")
    local active_path = rule == "generic-only" and "LUA_PATH"
      or "LUA_PATH_5_" .. version:sub(-1)
    local invalid_environment = {}
    for key, value in pairs(environment) do invalid_environment[key] = value end
    invalid_environment[active_path] = string.char(255)
    local invalid_active = assert(diagnostics.snapshot_context({
      cwd = "/tmp", environment = invalid_environment,
    }))
    eq(invalid_active.context.environment.path_rules.lua.startup_candidate,
      rule == "generic-only" and "generic-variable" or "versioned-variable")
    eq(invalid_active.context.environment.path_rules.lua.complete, false)
    local truncated_environment = {}
    for key, value in pairs(environment) do truncated_environment[key] = value end
    truncated_environment[active_path] = string.rep("y", 65537)
    local truncated_active = assert(diagnostics.snapshot_context({
      cwd = "/tmp", environment = truncated_environment,
    }))
    eq(truncated_active.context.environment.path_rules.lua.startup_candidate,
      rule == "generic-only" and "generic-variable" or "versioned-variable")
    eq(truncated_active.context.environment.path_rules.lua.complete, false)
    local invalid_environment_argument = diagnostics.snapshot_context({
      cwd = "/tmp", environment = false,
    })
    eq(invalid_environment_argument, nil)
    local oversized = assert(diagnostics.snapshot_context({
      cwd = string.rep("x", 4097), environment = { LUA_PATH = string.rep("y", 65537) },
    }))
    eq(oversized.limits.context_truncated, true)
    eq(oversized.limits.truncated, true)
    eq(oversized.context.working_directory.byte_length, 4097)
    eq(oversized.context.environment.variables[1].byte_length, 65537)
    assert(diagnostics.encode_snapshot(oversized))

    local original_version, original_jit = rawget(_G, "_VERSION"), rawget(_G, "jit")
    rawset(_G, "_VERSION", "Lua experimental")
    rawset(_G, "jit", nil)
    local unknown_ok, unknown = pcall(diagnostics.snapshot_context, {
      cwd = "/tmp", environment = environment,
    })
    rawset(_G, "_VERSION", original_version)
    rawset(_G, "jit", original_jit)
    assert(unknown_ok, unknown)
    eq(unknown.context.environment.path_rules.rule, "unknown")
    eq(unknown.context.complete, false)
    assert(diagnostics.encode_snapshot(unknown))
  end)

  T.test("U57 snapshot redaction is bounded, stable, and non-mutating", function()
    local environment = { LUA_PATH = false, LUA_CPATH = false }
    for minor = 1, 5 do
      environment["LUA_PATH_5_" .. minor] = false
      environment["LUA_CPATH_5_" .. minor] = false
    end
    local runtime = diagnostics.snapshot().runtime
    local rule = runtime.implementation and runtime.implementation:sub(1, 7) == "LuaJIT "
      and "generic-only" or (runtime.version == "Lua 5.1" and "generic-only"
        or "versioned-before-generic")
    if rule == "generic-only" then
      environment.LUA_PATH = "/private/home/project/?.lua"
      environment.LUA_CPATH = false
    else
      local minor = runtime.version:sub(-1)
      environment["LUA_PATH_5_" .. minor] = "/private/home/project/?.lua"
    end
    local snapshot = assert(diagnostics.snapshot_context({
      cwd = "/private/home/project", environment = environment,
    }, { include_debug_metadata = true }))
    snapshot.runtime.implementation = "/private/home/lua"
    snapshot.package.path = "/private/home/project/?.lua"
    snapshot.package.searchers.entries[1].source = "/private/home/project/searcher.lua"
    snapshot.package.loaded[#snapshot.package.loaded + 1] = {
      name = "private.module", value_type = "table", truthy = true,
    }
    snapshot.package.preload[#snapshot.package.preload + 1] = {
      name = "private", value_type = "function", truthy = true,
    }
    snapshot.adapters = diagnostics.array({ {
      id = "snapshot-redaction-fixture", api_version = 1,
      label = "Snapshot redaction fixture", operations = diagnostics.array(),
    } })
    snapshot.adapters[1].semantics = {
      ["/private/home/project/diagnostic.lua"] = "/private/home/metadata",
    }
    snapshot.limitations[#snapshot.limitations + 1] =
      "path /private/home/project; project metadata is internal"
    local original_path = snapshot.package.path
    local redacted = assert(diagnostics.redact_snapshot(snapshot, {
      path_prefixes = { "/private/home", "/private/home/project" },
    }))
    eq(snapshot.package.path, original_path)
    eq(redacted.redacted, true)
    local encoded = assert(diagnostics.encode_snapshot(redacted))
    for _, secret in ipairs({ "/private/home", "private.module", "private" }) do
      assert(not encoded:find(secret, 1, true), "redacted snapshot retained " .. secret)
    end
    assert(encoded:find("<redacted-path-1>", 1, true) ~= nil)
    assert(encoded:find("<module-1>", 1, true) ~= nil)
    assert(encoded:find("strings are bounded", 1, true) ~= nil)
    local decoded = assert(diagnostics.decode_snapshot(encoded))
    eq(decoded.redacted, true)
    eq(diagnostics.redact_snapshot(diagnostics.snapshot()), nil)
    eq(diagnostics.redact_snapshot(snapshot, { path_prefixes = { "" } }), nil)
    eq(diagnostics.redact_snapshot(snapshot, { path_prefixes = { "relative/private" } }), nil)
    local collision = assert(diagnostics.snapshot_context({ cwd = "/tmp", environment = {} }))
    collision.adapters = diagnostics.array({ {
      id = "snapshot-redaction-collision", api_version = 1,
      label = "Redaction collision fixture", operations = diagnostics.array(),
      semantics = {
        ["/private/home/a"] = true,
        ["<redacted-path-1>/a"] = false,
      },
    } })
    eq(diagnostics.redact_snapshot(collision, {
      path_prefixes = { "/private/home" },
    }), nil)
    eq(collision.adapters[1].semantics["/private/home/a"], true)
    local oversized = assert(diagnostics.snapshot_context({
      cwd = "/tmp", environment = {},
    }))
    oversized.package.path = string.rep("/", 5000)
    eq(diagnostics.redact_snapshot(oversized, { path_prefixes = { "/" } }), nil)
    eq(oversized.package.path, string.rep("/", 5000))
  end)
end
