return function(T, eq)
  local diagnostics = dofile(arg[1] .. "/src/diagnostics.lua")
  local resolver = require("resolver")
  local runtime = require("runtime")
  local fake = require("fake_platform")
  local profile = assert(runtime.detect(_VERSION, jit, math))
  local part = "__require_lens_runtime_fixture"

  local function searchers_test(fn)
    local pkg = package
    local field = profile.searchers_field
    local searchers = pkg[field]
    local original = {}
    for index, value in pairs(searchers) do original[index] = value end
    local loaded, preload = pkg.loaded, pkg.preload
    local prior_loaded, prior_preload = loaded[part], preload[part]
    local function prepare()
      for index in pairs(searchers) do searchers[index] = nil end
      loaded[part], preload[part] = nil, nil
    end
    prepare()
    local ok, err = pcall(fn, searchers, prepare)
    diagnostics.disable_trace()
    pkg.loaded, pkg.preload, pkg[field] = loaded, preload, searchers
    for index in pairs(searchers) do searchers[index] = nil end
    for index, value in pairs(original) do searchers[index] = value end
    loaded[part], preload[part] = prior_loaded, prior_preload
    if not ok then error(err, 0) end
  end

  T.test("runtime: searchers added or removed during lookup match require", function()
    searchers_test(function(searchers, prepare)
      local hits = 0
      local function setup()
        prepare()
        searchers[1] = function()
          searchers[2] = setmetatable({}, {
            __call = function(_, name)
              eq(name, part)
              return function() hits = hits + 1; return "from second" end
            end,
          })
          return 12345
        end
      end
      setup()
      local probe = assert(diagnostics.probe_searchers(part))
      eq(probe.selected_searcher, 2)
      eq(probe.searchers[1].outcome, "miss")
      eq(probe.searchers[1].return_type, "number")
      eq(hits, 0)
      setup()
      eq(require(part), "from second")
      eq(hits, 1)

      setup()
      local limited = assert(diagnostics.probe_searchers(part, { searcher_limit = 1 }))
      eq(limited.outcome, "uncertain")
      eq(limited.searchers_truncated, true)
      eq(limited.stopped_at, 2)

      local function remove_next()
        prepare()
        searchers[1] = function() searchers[2] = nil; return 12345 end
        searchers[2] = function() return function() return "unreachable" end end
      end
      remove_next()
      probe = assert(diagnostics.probe_searchers(part))
      eq(probe.outcome, "not-found")
      eq(probe.stopped_at, 2)
      remove_next()
      local ok, err = pcall(require, part)
      eq(ok, false)
      assert(err:find("12345", 1, true))
    end)
  end)

  T.test("runtime: public aliases are not registry evidence", function()
    searchers_test(function(searchers)
      local loaded = package.loaded
      loaded[part] = "registry result"
      package.loaded = setmetatable({ [part] = false }, {
        __index = function() error("unexpected __index") end,
        __eq = function() error("unexpected __eq") end,
      })
      eq(assert(diagnostics.inspect(part)).registry.status, "not-requested")
      local info = assert(diagnostics.inspect(part, { include_registry = true }))
      eq(info.loaded.present, true)
      eq(info.loaded.truthy, false)
      eq(info.registry.loaded.same_public_table, false)
      eq(info.registry.loaded.value_type, "string")
      eq(info.registry.loaded.truthy, true)
      eq(require(part), "registry result")
      assert(diagnostics.encode_json(info))
    end)
    local field = profile.searchers_field
    if field == "searchers" then
      local before, decoy = package.searchers, package.loaders
      package.searchers, package.loaders = nil, {}
      local result, err = diagnostics.probe_searchers(part)
      package.searchers, package.loaders = before, decoy
      eq(result, nil)
      assert(err:find("package.searchers", 1, true))
    end
  end)

  T.test("runtime: stock preload source follows the pinned implementation", function()
    local loaders = package[profile.searchers_field]
    local stock = loaders[1]
    searchers_test(function(searchers)
      searchers[1] = stock
      package.preload[part] = function() return "original" end
      package.preload = { [part] = function() return "replacement" end }
      local info = diagnostics.inspect(part, { include_registry = true })
      eq(info.preload.value_type, "function")
      eq(info.registry.preload.same_public_table == true, false)
      local result = require(part)
      eq(result, profile.preload_source == "registry" and "original" or "replacement")
    end)
  end)

  T.test("runtime: snapshots truncate valid UTF-8 only at a character boundary", function()
    local saved = package.path
    package.path = string.rep("x", 65535) .. "\195\169"
    local state = diagnostics.snapshot()
    package.path = saved
    eq(#state.package.path, 65535)
    eq(state.package.path_truncated, true)
    assert(diagnostics.encode_snapshot(state))
    local old = os.setlocale(nil, "collate")
    os.setlocale("en_IN.utf8", "collate")
    local encoded = diagnostics.encode_json({ Z = 1, a = 2 })
    os.setlocale(old, "collate")
    eq(encoded, '{"Z":1,"a":2}')
  end)

  if profile.family == "LuaJIT" then
    T.test("runtime: extension types do not invalidate frozen snapshots", function()
      local ffi = require("ffi")
      local null = ffi.cast("void *", nil)
      searchers_test(function(searchers)
        package.loaded[part], package.preload[part], searchers[1] = null, null, null
        local live = assert(diagnostics.inspect(part))
        eq(live.loaded.value_type, "cdata")
        eq(live.loaded.present, true)
        eq(live.loaded.truthy, true)
        eq(require(part), null)
        local one = diagnostics.snapshot()
        local two = assert(diagnostics.snapshot_context({ cwd = "/fixture", environment = {} }))
        for _, value in ipairs({ one, two }) do
          eq(value.limits.truncated, true)
          eq(value.limits.loaded_truncated, true)
          eq(value.limits.preload_truncated, true)
          eq(value.package.searchers.length, 1)
          eq(value.package.searchers.truncated, true)
          eq(value.package.searchers.terminated_at, 2)
          for _, item in ipairs(value.package.loaded) do assert(item.name ~= part) end
          assert(diagnostics.decode_snapshot(assert(diagnostics.encode_snapshot(value))))
        end
      end)
    end)
  end

  T.test("runtime: traced loader protocol and cache hit agree with require", function()
    searchers_test(function(searchers)
      local marker = {}
      local calls, loader_args = 0, 0
      searchers[1] = function(name)
        eq(name, part)
        return function(...)
          calls = calls + 1
          loader_args = select("#", ...)
          if loader_args == 2 then eq(select(2, ...), marker) end
          return "value"
        end, marker
      end
      assert(diagnostics.enable_load_trace())
      eq(select("#", require(part)), profile.require_result_count)
      eq(select("#", require(part)), profile.cached_result_count)
      eq(loader_args, profile.loader_argument_count)
      eq(calls, 1)
      local events = diagnostics.disable_trace().events
      eq(events[2].kind, "searcher-start")
      eq(events[2].argument_types, "string")
      eq(events[3].return_types, "function,table")
      eq(events[4].argument_count, profile.loader_argument_count)
      eq(events[4].argument_types, loader_args == 1 and "string" or "string,table")
      eq(events[5].result_types, "string")
    end)
  end)

  T.test("runtime: trace budgets and changed slots do not alter callbacks", function()
    searchers_test(function(searchers)
      local function a() return nil, false, nil end
      local function b() return "second" end
      searchers[1], searchers[2] = a, b
      assert(diagnostics.enable_searcher_trace({ event_byte_limit = 1 }))
      searchers[2]("name")
      local tiny = diagnostics.disable_trace()
      eq(tiny.truncated, true)
      eq(#tiny.events, 0)
      assert(diagnostics.enable_searcher_trace())
      local retained = searchers[1]
      searchers[2], searchers[1] = searchers[1], searchers[2]
      local stopped = diagnostics.disable_trace()
      eq(stopped.changed, 2)
      eq(stopped.truncated, true)
      eq(searchers[1], b)
      eq(searchers[2], a)
      eq(select("#", retained()), 3)
      searchers[1] = setmetatable({}, { __call = function() return function() return true end end })
      assert(diagnostics.enable_load_trace())
      eq(require(part), true)
      eq(diagnostics.disable_trace().truncated, true)
    end)
  end)

  T.test("redaction: module graphs mask identifiers in findings without changing schema values", function()
    local render = require("render")
    local private = "internal.private"
    for version = 1, 4 do
      local report = {
        schema_version = version, module = private, primary = "C_FILE", outcome = "located",
        findings = { { code = "C_FILE", confidence = "observed", action = "Check internal.private.",
          evidence = "Fetched '" .. private .. "' via luaopen_internal_private." } },
        limits = { "Embedded data: luaJIT_BC_internal_private." },
      }
      local redacted = assert(render.redact(report))
      eq(redacted.primary, "C_FILE")
      eq(redacted.findings[1].code, "C_FILE")
      eq(redacted.outcome, "located")
      eq(report.module, private)
      if version == 1 then
        eq(redacted.module, private)
        eq(redacted.findings[1].evidence, report.findings[1].evidence)
      else
        assert(redacted.module ~= private)
        assert(redacted.findings[1].action:find(redacted.module, 1, true))
        assert(not redacted.findings[1].evidence:find("internal", 1, true))
        assert(not redacted.limits[1]:find("internal", 1, true))
      end
    end
  end)

  T.test("resolver: cutoffs, long expansions and changed searchers stay uncertain", function()
    local config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" }
    local ctx = {
      name = "abc", name_path = "abc", version = _VERSION, profile = profile,
      config = config, path = "", cpath = "missing;hidden", template_budget = 1,
      loaded = {}, preload = {}, searchers_ok = true,
    }
    local r = resolver.resolve(ctx, fake.new({}))
    eq(r.no_match, false)
    eq(#r.relevant_limits, 1)
    ctx.path = string.rep("?", 3000)
    ctx.cpath = "a"
    local platform = fake.new({ classes = { a = { kind = "regular", readable = true } } })
    r = resolver.resolve(ctx, platform)
    eq(#platform.calls, 1)
    eq(r.candidates[1].state, "uninspected")
    assert(r.candidates[1].path:find("9000", 1, true))
    assert(#r.candidates[1].path < 64)
    eq(r.selected_kind, "provisional")
    ctx.path, ctx.cpath, ctx.searchers_ok = "a", "a", false
    ctx.preload.abc = function() error("must not run") end
    r = resolver.resolve(ctx, platform)
    eq(r.selected, nil)
    eq(r.candidates[1].state, "provisional")
    eq(r.candidates[2].state, "possible")
    eq(runtime.detect("Lua 5.1", { version = "LuaJIT 2.10" }), nil)
  end)
end
