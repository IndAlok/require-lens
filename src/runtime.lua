-- Runtime capabilities derived from the Lua implementation and version.
-- Keep version-specific loading rules here instead of scattering version
-- comparisons through the resolver and report code.

local M = {}

local function stock_profile(version)
  local minor = version:match("^Lua 5%.([1-5])$")
  if minor == nil then return nil end
  minor = tonumber(minor)
  local old_api = minor == 1
  local modern_path = minor >= 4
  local profile = {
    version = version,
    family = "PUC Lua",
    implementation = "PUC Lua",
    major = 5,
    minor = minor,
    searchers_field = old_api and "loaders" or "searchers",
    has_package_searchpath = minor >= 2,
    versioned_path_environment = minor >= 2,
    preserve_empty_path_templates = modern_path,
    searcher_result_count = old_api and 1 or 2,
    loader_argument_count = old_api and 1 or 2,
    require_result_count = modern_path and 2 or 1,
    cached_result_count = 1,
    preload_source = old_api and "package-environment" or "registry",
    c_hyphen_rule = old_api and "suffix" or "prefix_then_suffix",
    cycle_guard = old_api and "sentinel" or "none",
    has_c_root_searcher = true,
    stock_searcher_count = 4,
    bytecode_family = version,
    native_api_family = "PUC Lua " .. version:sub(-3),
  }
  return profile
end

-- Returns a capability record, or nil and a stable error message. LuaJIT's
-- `jit` table is inspected with raw access because this also runs in a fresh
-- diagnostic process that may be given a modified runtime.
function M.detect(version, jit_info, math_table)
  if type(version) ~= "string" then
    return nil, "runtime version is not a string"
  end

  local profile
  local jit_version = type(jit_info) == "table" and rawget(jit_info, "version") or nil
  if type(jit_info) == "table" and
    (type(jit_version) ~= "string" or not jit_version:match("^LuaJIT")) then
    return nil, "unrecognized JIT runtime; LuaJIT 2.1 is supported only when jit.version identifies it"
  end
  if type(jit_version) == "string" and jit_version:match("^LuaJIT") then
    if version ~= "Lua 5.1" or (jit_version ~= "LuaJIT 2.1"
      and not jit_version:match("^LuaJIT 2%.1[%.%-]")) then
      return nil, "unsupported runtime " .. jit_version
        .. "; supported runtimes are PUC Lua 5.1-5.5 and LuaJIT 2.1"
    end
    profile = {
      version = version,
      runtime_name = jit_version,
      family = "LuaJIT",
      implementation = "LuaJIT 2.1",
      major = 5,
      minor = 1,
      searchers_field = "loaders",
      has_package_searchpath = true,
      versioned_path_environment = false,
      preserve_empty_path_templates = false,
      searcher_result_count = 1,
      loader_argument_count = 1,
      require_result_count = 1,
      cached_result_count = 1,
      preload_source = "package-environment",
      c_hyphen_rule = "suffix",
      cycle_guard = "sentinel",
      has_c_root_searcher = true,
      stock_searcher_count = 4,
      bytecode_family = "LuaJIT",
      native_api_family = "LuaJIT 2.1",
    }
  else
    profile = stock_profile(version)
  end

  if profile == nil then
    return nil, "unsupported runtime " .. version
      .. "; supported runtimes are PUC Lua 5.1-5.5 and LuaJIT 2.1"
  end

  local maxinteger = type(math_table) == "table" and rawget(math_table, "maxinteger") or nil
  if type(maxinteger) == "number" then
    profile.integer_representation = maxinteger <= 2147483647 and "int32" or "int64"
  else
    profile.integer_representation = "number"
  end
  return profile
end

function M.for_version(version)
  if type(version) ~= "string" then return nil end
  if version:match("^LuaJIT 2%.1") then
    return M.detect("Lua 5.1", { version = version })
  end
  return M.detect(version)
end

function M.entry_points(name, ignore_mark, profile)
  profile = profile or M.for_version("Lua 5.3")
  local converted = (name:gsub("%.", "_"))
  if ignore_mark ~= nil and ignore_mark ~= "" then
    local pos = converted:find(ignore_mark, 1, true)
    if pos ~= nil then
      if profile and profile.c_hyphen_rule == "suffix" then
        return "luaopen_" .. converted:sub(pos + 1), nil
      end
      return "luaopen_" .. converted:sub(1, pos - 1),
        "luaopen_" .. converted:sub(pos + 1)
    end
  end
  return "luaopen_" .. converted, nil
end

function M.bytecode_entry_point(name, ignore_mark, profile)
  if not profile or profile.family ~= "LuaJIT" then return nil end
  local entry = M.entry_points(name, ignore_mark, profile)
  return "luaJIT_BC_" .. entry:sub(#"luaopen_" + 1)
end

return M
