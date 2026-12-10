local function env(name)
  return assert(vim.env[name], "missing environment variable " .. name)
end

local function write_failure(message)
  local path = env("REQUIRE_LENS_NEOVIM_ERROR")
  local file = assert(io.open(path, "wb"))
  file:write(message)
  file:close()
end

local diagnostics
local adapter
local vim_loader
local trace_active = false
local loader_enabled = false

local function run()
  local mode = env("REQUIRE_LENS_MODE")
  assert(mode == "default" or mode == "cached", "invalid fixture mode")
  if mode == "cached" then vim_loader = require("vim.loader") end
  diagnostics = dofile(env("REQUIRE_LENS_DIAGNOSTICS"))
  adapter = dofile(env("REQUIRE_LENS_ADAPTER"))
  assert(diagnostics.register_adapter(adapter))

  local first = env("REQUIRE_LENS_RTP_FIRST")
  local second = env("REQUIRE_LENS_RTP_SECOND")
  local cache = env("REQUIRE_LENS_CACHE")
  local marker = env("REQUIRE_LENS_MARKER")
  vim.o.runtimepath = first .. "," .. second

  local function call(operation, input)
    local result, err = diagnostics.run_adapter(adapter.id, operation, input or {}, {
      allow_execution = true,
    })
    assert(result, err)
    assert(result.outcome == "ok", result.error or result.error_type or result.outcome)
    return result.data
  end

  assert(call("identify") == true)
  local initial = call("snapshot", { include_cache_path = true })
  assert(initial.status == "ok")
  assert(initial.observation == "cooperative-live")
  assert(initial.runtime.family == "Neovim")
  assert(initial.runtime.version == nil)
  assert(initial.package.searchers.field == "loaders")
  assert(initial.vim_loader.loaded == (mode == "cached"))
  assert((rawget(package.loaded, "vim.loader") ~= nil) == (mode == "cached"))
  assert(rawget(package.loaded, "vim.version") == nil)
  assert(initial.runtimepath[1] == first, vim.inspect(initial.runtimepath))
  assert(initial.runtimepath[2] == second, vim.inspect(initial.runtimepath))
  local nvim_searcher_seen = false
  for _, item in ipairs(initial.package.searchers.entries) do
    if item.is_nvim_default_loader then nvim_searcher_seen = true end
  end
  assert(nvim_searcher_seen, "snapshot did not identify the Neovim default searcher")

  local module = "rl_neovim_fixture"
  local pattern_module = "rl_neovim_pattern_fixture"
  local top_module = "rl_neovim_top_fixture"
  local inspected = call("inspect", { module = module, include_cache_path = true })
  assert(inspected.status == "runtime-candidates")
  assert(inspected.candidate_scope == "Neovim runtimepath Lua files")
  assert(inspected.evidence_source == "nvim.api.nvim__get_runtime")
  assert(#inspected.candidates == 2, vim.inspect(inspected.candidates))
  assert(inspected.candidates[1].path == first .. "/lua/" .. module .. ".lua")
  assert(inspected.candidates[2].path == second .. "/lua/" .. module .. ".lua")
  if mode == "cached" then
    local found = vim_loader.find(module, { all = true })
    assert(#found == 2)
    assert(found[1].modpath == inspected.candidates[1].path)
    assert(found[2].modpath == inspected.candidates[2].path)
  end
  local marker_file = io.open(marker, "rb")
  assert(marker_file == nil, "inspection executed the target module")

  local pattern_inspected = call("inspect", { module = pattern_module })
  assert(pattern_inspected.status == "runtime-candidates")
  assert(#pattern_inspected.candidates == 2, vim.inspect(pattern_inspected.candidates))
  assert(pattern_inspected.candidates[1].path
    == first .. "/lua/" .. pattern_module .. "/init.lua")
  assert(pattern_inspected.candidates[2].path
    == second .. "/lua/" .. pattern_module .. ".lua")
  local top_inspected = call("inspect", { module = top_module })
  assert(top_inspected.status == "runtime-candidates")
  assert(top_inspected.candidate_order
    == "Neovim default package loader pattern order")
  assert(top_inspected.candidates[1].path == first .. "/lua/" .. top_module .. ".lua")
  assert(top_inspected.candidates[2].path
    == first .. "/lua/" .. top_module .. "/init.lua")

  local preloaded_name = "rl_neovim_preloaded"
  local preload_called = false
  package.preload[preloaded_name] = function()
    preload_called = true
    return "preloaded"
  end
  local preloaded = call("inspect", { module = preloaded_name })
  assert(preloaded.preload_registered and preloaded.preload_type == "function")
  assert(not preload_called, "inspection invoked a preload loader")

  local cached_name = "rl_neovim_false_cached"
  package.loaded[cached_name] = false
  local cached = call("inspect", { module = cached_name })
  assert(cached.loaded_present and cached.loaded_type == "boolean")
  assert(cached.loaded_truthy == false)
  package.loaded[cached_name] = nil

  local trace = assert(diagnostics.enable_load_trace({ include_messages = true }))
  trace_active = true
  local loaded_ok, loaded_value = pcall(require, module)
  local trace_result = diagnostics.disable_trace()
  trace_active = false
  assert(loaded_ok, loaded_value)
  assert(loaded_value == "first")
  assert(trace_result.active == false and trace_result.changed == 0)
  local loader_finished = false
  for _, event in ipairs(trace_result.events) do
    if event.kind == "loader-finish" and event.module == module then
      loader_finished = true
    end
  end
  assert(loader_finished, "load trace missed the Neovim runtime loader")
  local pattern_trace = assert(diagnostics.enable_load_trace({ include_messages = true }))
  trace_active = true
  local pattern_ok, pattern_value = pcall(require, pattern_module)
  local pattern_result = diagnostics.disable_trace()
  trace_active = false
  assert(pattern_ok, pattern_value)
  assert(pattern_value == "pattern-first-init")
  assert(pattern_result.active == false and pattern_result.changed == 0)
  local pattern_loader_finished = false
  for _, event in ipairs(pattern_result.events) do
    if event.kind == "loader-finish" and event.module == pattern_module then
      pattern_loader_finished = true
    end
  end
  assert(pattern_loader_finished, "load trace missed the init.lua candidate loader")
  local top_ok, top_value = pcall(require, top_module)
  assert(top_ok, top_value)
  assert(top_value == "top-flat")
  if mode == "cached" then
    assert(vim_loader.enabled == false)
    vim_loader.path = cache
    vim_loader.enable(true)
    loader_enabled = true
    local enabled_snapshot = call("snapshot", { include_cache_path = true })
    assert(enabled_snapshot.vim_loader.enabled == true)
    assert(enabled_snapshot.vim_loader.cache_path == cache)
    local cache_module = "rl_neovim_cache_fixture"
    local cache_inspected = call("inspect", { module = cache_module })
    assert(cache_inspected.status == "runtime-candidates")
    assert(cache_inspected.evidence_source == "nvim.api.nvim__get_runtime")
    assert(cache_inspected.candidates[1].path
      == first .. "/lua/" .. cache_module .. ".lua")
    local cached_trace = assert(diagnostics.enable_load_trace({ include_messages = true }))
    trace_active = true
    local cache_ok, cache_value = pcall(require, cache_module)
    local cache_trace = diagnostics.disable_trace()
    trace_active = false
    assert(cache_ok, cache_value)
    assert(cache_value == "cached-first")
    assert(cache_trace.active == false and cache_trace.changed == 0)
    local cached_loader_finished = false
    for _, event in ipairs(cache_trace.events) do
      if event.kind == "loader-finish" and event.module == cache_module then
        cached_loader_finished = true
      end
    end
    assert(cached_loader_finished, "load trace missed vim.loader's cached loader")
    local scan = assert(vim.uv.fs_scandir(cache))
    local saw_cache = false
    while true do
      local name = vim.uv.fs_scandir_next(scan)
      if name == nil then break end
      if name:match("%.luac$") then saw_cache = true end
    end
    assert(saw_cache, "vim.loader did not write a bytecode cache entry")

    local cache_pattern_module = "rl_neovim_cache_pattern_fixture"
    local cache_pattern_inspected = call("inspect", { module = cache_pattern_module })
    assert(cache_pattern_inspected.status == "runtime-candidates")
    assert(#cache_pattern_inspected.candidates == 2)
    assert(cache_pattern_inspected.candidates[1].path
      == first .. "/lua/" .. cache_pattern_module .. "/init.lua")
    assert(cache_pattern_inspected.candidates[2].path
      == second .. "/lua/" .. cache_pattern_module .. ".lua")
    local cache_pattern_ok, cache_pattern_value = pcall(require, cache_pattern_module)
    assert(cache_pattern_ok, cache_pattern_value)
    assert(cache_pattern_value == "cache-pattern-first-init")
    local cache_top_module = "rl_neovim_cache_top_fixture"
    local cache_top_inspected = call("inspect", { module = cache_top_module })
    assert(cache_top_inspected.status == "runtime-candidates")
    assert(cache_top_inspected.candidate_order == "loaded vim.loader pattern order")
    assert(cache_top_inspected.candidates[1].path
      == first .. "/lua/" .. cache_top_module .. "/init.lua")
    assert(cache_top_inspected.candidates[2].path
      == first .. "/lua/" .. cache_top_module .. ".lua")
    local cache_top_found = vim_loader.find(cache_top_module, { all = true })
    assert(cache_top_found[1].modpath == cache_top_inspected.candidates[1].path)
    assert(cache_top_found[2].modpath == cache_top_inspected.candidates[2].path)
    local cache_top_ok, cache_top_value = pcall(require, cache_top_module)
    assert(cache_top_ok, cache_top_value)
    assert(cache_top_value == "cache-top-init")
    vim_loader.enable(false)
    loader_enabled = false
    assert(call("snapshot").vim_loader.enabled == false)
  end
  assert(diagnostics.unregister_adapter(adapter.id))
  return "Neovim " .. mode .. " loader: PASS"
end

local ok, result = xpcall(run, debug.traceback)
if trace_active and diagnostics then pcall(diagnostics.disable_trace) end
if loader_enabled and vim_loader and type(vim_loader.enable) == "function" then
  pcall(vim_loader.enable, false)
end
if not ok then
  write_failure(tostring(result))
  vim.cmd("cquit 1")
end
io.write(result, "\n")
vim.cmd("qa!")
