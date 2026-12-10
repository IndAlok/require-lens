-- Require Lens entry shim. This prefix of the bundle must parse under Lua
-- 5.1 and must reject unsupported runtimes before any module source is
-- compiled. It intentionally uses only old-compatible syntax.

local function shim_error(message)
  io.stderr:write("require-lens: " .. message .. "\n")
  os.exit(2)
end

if _VERSION ~= "Lua 5.1" and _VERSION ~= "Lua 5.2" and _VERSION ~= "Lua 5.3"
  and _VERSION ~= "Lua 5.4" and _VERSION ~= "Lua 5.5" then
  shim_error("unsupported runtime " .. tostring(_VERSION)
    .. "; Require Lens supports PUC Lua 5.1-5.5 and LuaJIT 2.1")
end
if type(arg) ~= "table" then
  shim_error("--lua must name a standalone Lua interpreter (no arg table)")
end
local global_table = type(_G) == "table" and _G or {}
local jit_info = rawget(global_table, "jit")
if type(jit_info) == "table" then
  local jit_version = rawget(jit_info, "version")
  if _VERSION ~= "Lua 5.1" or type(jit_version) ~= "string"
    or (jit_version ~= "LuaJIT 2.1" and not jit_version:match("^LuaJIT 2%.1[%.%-]")) then
    shim_error("unsupported JIT runtime; supported runtimes include LuaJIT 2.1")
  end
end
local package_table = rawget(global_table, "package")
local searcher_field = _VERSION == "Lua 5.1" and "loaders" or "searchers"
if type(package_table) ~= "table"
  or type(rawget(package_table, "path")) ~= "string"
  or type(rawget(package_table, "cpath")) ~= "string"
  or type(rawget(package_table, "config")) ~= "string"
  or type(rawget(package_table, "loaded")) ~= "table"
  or type(rawget(package_table, "preload")) ~= "table"
  or type(rawget(package_table, searcher_field)) ~= "table" then
  shim_error("--lua must name a standalone Lua interpreter "
    .. "(required package state is missing or has the wrong type)")
end

local modules = {}
local cache = {}

local function compile_module(name, source)
  -- A chunk receives its arguments as `...`, not as a named `require`.
  -- Bind the private loader as a local so project modules can never reach
  -- the user's package.loaded/preload/searchers through the global require.
  local wrapped = "local require = ...\n" .. source
  local chunk, err
  if loadstring ~= nil then
    chunk, err = loadstring(wrapped, "@require-lens:" .. name)
  else
    chunk, err = load(wrapped, "@require-lens:" .. name, "t")
  end
  if chunk == nil then
    shim_error("internal error: cannot compile module '" .. name .. "': " .. tostring(err))
  end
  modules[name] = chunk
end

local function private_require(name)
  local factory = modules[name]
  if factory == nil then
    error("Require Lens internal module is not bundled: " .. tostring(name), 2)
  end
  local cached = cache[name]
  if cached ~= nil then
    return cached
  end
  local value = factory(private_require)
  if value == nil then
    value = true
  end
  cache[name] = value
  return value
end
