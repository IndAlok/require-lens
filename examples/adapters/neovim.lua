-- Cooperative diagnostics for an initialized Neovim Lua environment.
-- Operations inspect runtime state but never load the requested module.

local rawget_value = rawget
local next_value = next
local type_value = type
local protected_call = pcall
local string_find = string.find
local string_gsub = string.gsub
local string_sub = string.sub
local sort = table.sort
local ipairs_values = ipairs

local function nvim_state()
  local globals = rawget_value(_G, "vim")
  if type_value(globals) ~= "table" then return nil end
  local api = rawget_value(globals, "api")
  local package_table = rawget_value(_G, "package")
  if type_value(api) ~= "table" or type_value(package_table) ~= "table" then
    return nil
  end
  return globals, api, package_table
end

local function valid_module(module)
  if type_value(module) ~= "string" or #module == 0 or #module > 255
    or string_sub(module, 1, 1) == "." or string_sub(module, -1) == "."
    or string_find(module, "..", 1, true) ~= nil
    or string_find(module, "[^A-Za-z0-9_.%-]") ~= nil then
    return false
  end
  return true
end

local function bounded_string(value, limit)
  if type_value(value) ~= "string" then return nil, false end
  if #value <= limit then return value, false end
  return string_sub(value, 1, limit), true
end

local function runtime_paths(api)
  local list = rawget_value(api, "nvim_list_runtime_paths")
  if type_value(list) ~= "function" then return nil, "api-unavailable" end
  local ok, values = protected_call(list)
  if not ok or type_value(values) ~= "table" then return nil, "api-error" end
  local result = {}
  local truncated = false
  for index = 1, 1024 do
    local value = rawget_value(values, index)
    if value == nil then break end
    if type_value(value) == "string" then
      if #value <= 4096 then
        result[#result + 1] = value
      else
        truncated = true
      end
    else
      truncated = true
    end
    if index == 1024 and rawget_value(values, index + 1) ~= nil then
      truncated = true
    end
  end
  return result, truncated
end

local function named_state(values, limit)
  local entries, truncated, visited = {}, false, 0
  if type_value(values) ~= "table" then return entries, true end
  local key, value = next_value(values)
  while key ~= nil do
    visited = visited + 1
    if #entries >= limit or visited > limit * 2 then
      truncated = true
      break
    end
    if type_value(key) == "string" and #key <= 255 then
      entries[#entries + 1] = {
        name = key,
        value_type = type_value(value),
        truthy = not not value,
      }
    elseif type_value(key) ~= "string" then
      truncated = true
    end
    key, value = next_value(values, key)
  end
  sort(entries, function(left, right) return left.name < right.name end)
  return entries, truncated
end

local function searcher_state(globals, package_table)
  local values = rawget_value(package_table, "searchers")
  local field = "searchers"
  if values == nil then
    values = rawget_value(package_table, "loaders")
    field = "loaders"
  end
  local entries = {}
  if type_value(values) ~= "table" then
    return { field = field, available = false, entries = entries }
  end
  local nvim_loader = rawget_value(globals, "_load_package")
  local terminated_at
  for index = 1, 64 do
    local searcher = rawget_value(values, index)
    if searcher == nil then
      terminated_at = index
      break
    end
    entries[#entries + 1] = {
      index = index,
      value_type = type_value(searcher),
      is_nvim_default_loader = searcher == nvim_loader,
    }
  end
  return {
    field = field,
    available = true,
    entries = entries,
    terminated_at = terminated_at,
    truncated = terminated_at == nil,
  }
end

local function loaded_loader(package_table)
  local loaded = rawget_value(package_table, "loaded")
  if type_value(loaded) ~= "table" then return nil end
  local loader = rawget_value(loaded, "vim.loader")
  return type_value(loader) == "table" and loader or nil
end

local function loader_state(package_table, include_cache_path)
  local loader = loaded_loader(package_table)
  if loader == nil then
    return { available = false, loaded = false, find_available = false }
  end
  local enabled = rawget_value(loader, "enabled")
  local result = {
    available = true,
    loaded = true,
    find_available = type_value(rawget_value(loader, "find")) == "function",
    enable_available = type_value(rawget_value(loader, "enable")) == "function",
  }
  if type_value(enabled) == "boolean" then
    result.enabled = enabled
    result.enabled_evidence = "vim.loader.enabled implementation field"
  else
    result.enabled = "unknown"
  end
  if include_cache_path == true then
    local path = rawget_value(loader, "path")
    if type_value(path) == "string" and #path <= 4096 then
      result.cache_path = path
      result.cache_path_evidence = "vim.loader.path implementation field"
    end
  end
  return result
end

local function runtime_candidates(api, module, vim_loader_enabled)
  -- This is the private API called by Neovim's own default package searcher.
  -- It reports runtime candidates without loading vim.loader or target modules.
  local get_runtime = rawget_value(api, "nvim__get_runtime")
  if type_value(get_runtime) ~= "function" then
    return nil, "runtimepath-search-unavailable", nil, "nvim.api.nvim__get_runtime"
  end
  local basename = string_gsub(module, "%.", "/")
  local patterns = {
    "lua/" .. basename .. ".lua",
    "lua/" .. basename .. "/init.lua",
  }
  -- vim.loader.find uses /init.lua before .lua for top-level modules. Its
  -- active state is read from package.loaded only; it is never loaded here.
  if vim_loader_enabled and string_find(module, ".", 1, true) == nil then
    patterns[1], patterns[2] = patterns[2], patterns[1]
  end
  local ok, found = protected_call(get_runtime, patterns, true, { is_lua = true })
  if not ok or type_value(found) ~= "table" then
    return nil, "runtimepath-search-error", type_value(found),
      "nvim.api.nvim__get_runtime"
  end
  local results = {}
  local truncated = false
  for index = 1, 256 do
    local path = rawget_value(found, index)
    if path == nil then break end
    if type_value(path) == "string" and #path <= 4096 then
      results[#results + 1] = {
        index = index,
        path = path,
        module = module,
        evidence_source = "nvim.api.nvim__get_runtime",
      }
    else
      truncated = true
    end
    if index == 256 and rawget_value(found, index + 1) ~= nil then truncated = true end
  end
  local status = #results > 0 and "runtime-candidates"
    or truncated and "incomplete" or "not-found"
  return results, status,
    nil, "nvim.api.nvim__get_runtime", truncated
end

local function snapshot(input)
  local globals, api, package_table = nvim_state()
  if globals == nil then return { status = "not-neovim" } end
  input = type_value(input) == "table" and input or {}
  local limit = rawget_value(input, "max_names") or 2048
  if type_value(limit) ~= "number" or limit % 1 ~= 0 or limit < 1 or limit > 4096 then
    return { status = "invalid-limit" }
  end

  local paths, paths_truncated = runtime_paths(api)
  if paths == nil then return { status = paths_truncated } end
  local loaded, loaded_truncated = named_state(
    rawget_value(package_table, "loaded"), limit)
  local preload, preload_truncated = named_state(
    rawget_value(package_table, "preload"), limit)
  local version = rawget_value(globals, "version")
  if type_value(version) ~= "function" then
    local loaded_table = rawget_value(package_table, "loaded")
    local version_module = type_value(loaded_table) == "table"
      and rawget_value(loaded_table, "vim.version") or nil
    version = type_value(version_module) == "table"
      and rawget_value(version_module, "version") or nil
  end
  local version_data
  if type_value(version) == "function" then
    local ok, value = protected_call(version)
    if ok and type_value(value) == "table" then
      version_data = {}
      for _, key in ipairs_values({ "major", "minor", "patch", "api_level" }) do
        local item = rawget_value(value, key)
        if type_value(item) == "number" then version_data[key] = item end
      end
      local build = rawget_value(value, "build")
      if type_value(build) == "string" and #build <= 128 then
        version_data.build = build
      end
    end
  end

  local path, path_truncated = bounded_string(rawget_value(package_table, "path"), 65536)
  local cpath, cpath_truncated = bounded_string(rawget_value(package_table, "cpath"), 65536)
  local config, config_truncated = bounded_string(rawget_value(package_table, "config"), 4096)
  local jit_table = rawget_value(_G, "jit")
  local jit_version = type_value(jit_table) == "table"
    and rawget_value(jit_table, "version") or nil
  return {
    status = "ok",
    observation = "cooperative-live",
    runtime = {
      family = "Neovim",
      version = version_data,
      lua_version = rawget_value(_G, "_VERSION"),
      jit_version = type_value(jit_version) == "string" and jit_version or nil,
    },
    runtimepath = paths,
    package = {
      path = path,
      cpath = cpath,
      config = config,
      searchers = searcher_state(globals, package_table),
    },
    loaded = loaded,
    preload = preload,
    vim_loader = loader_state(
      package_table, rawget_value(input, "include_cache_path")),
    limits = {
      names = limit,
      runtimepath_truncated = paths_truncated,
      loaded_truncated = loaded_truncated,
      preload_truncated = preload_truncated,
      package_path_truncated = path_truncated,
      package_cpath_truncated = cpath_truncated,
      package_config_truncated = config_truncated,
    },
  }
end

local function inspect(input)
  local globals, api, package_table = nvim_state()
  if globals == nil then return { status = "not-neovim" } end
  local module = type_value(input) == "table" and rawget_value(input, "module") or nil
  if not valid_module(module) then return { status = "invalid-module" } end
  local loaded_table = rawget_value(package_table, "loaded")
  local preload_table = rawget_value(package_table, "preload")
  local loader = loaded_loader(package_table)
  local vim_loader_enabled = loader ~= nil
    and rawget_value(loader, "enabled") == true
  local loaded, preload
  if type_value(loaded_table) == "table" then
    loaded = rawget_value(loaded_table, module)
  end
  if type_value(preload_table) == "table" then
    preload = rawget_value(preload_table, module)
  end
  local candidates, status, error_type, evidence_source, truncated =
    runtime_candidates(api, module, vim_loader_enabled)
  if candidates == nil then
    return {
      status = status,
      module = module,
      error_type = error_type,
      evidence_source = evidence_source,
      loaded_present = loaded ~= nil,
      loaded_type = type_value(loaded),
      preload_registered = preload ~= nil,
      preload_type = type_value(preload),
    }
  end
  return {
    status = status,
    module = module,
    candidate_scope = "Neovim runtimepath Lua files",
    candidate_order = vim_loader_enabled
      and "loaded vim.loader pattern order"
      or "Neovim default package loader pattern order",
    evidence_source = evidence_source,
    candidates = candidates,
    candidates_truncated = truncated,
    loaded_present = loaded ~= nil,
    loaded_type = type_value(loaded),
    loaded_truthy = not not loaded,
    preload_registered = preload ~= nil,
    preload_type = type_value(preload),
    vim_loader = loader_state(package_table, type_value(input) == "table"
      and rawget_value(input, "include_cache_path") or false),
    limitations = {
      "Runtime candidates come from Neovim's private nvim__get_runtime API, not arbitrary searchers.",
      "Candidate presence does not establish that require will load or execute the file successfully.",
      "vim.loader may use cached runtimepath indexes that this inspection does not read or refresh.",
      "Native module candidates, package.path fallback and package.cpath are not resolved here.",
      "Neovim may cache runtimepath module indexes; the adapter does not clear or inspect that cache.",
    },
  }
end

local function identify()
  return nvim_state() ~= nil
end

return {
  api_version = 1,
  id = "neovim-runtimepath",
  label = "Neovim runtimepath and loader inspection",
  semantics = {
    selection = "Uses nvim.api.nvim__get_runtime to list runtimepath Lua candidates in reported order.",
    state = "Reports loaded/preload presence and types without invoking their values.",
  },
  limitations = {
    "Operations are explicit in-process callbacks and may call the Neovim API.",
    "The adapter never calls require, vim.loader.enable, vim.loader.reset, or target loaders.",
    "The private runtime API does not represent arbitrary custom searchers or prove a successful load.",
    "vim.loader enabled and cache-path fields are implementation fields and may change between Neovim releases.",
    "Paths in snapshots and candidate reports may reveal user or project locations.",
  },
  identify = identify,
  snapshot = snapshot,
  inspect = inspect,
}
