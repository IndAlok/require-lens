-- Require Lens entry shim. This prefix of the bundle must parse under Lua
-- 5.1 and must reject unsupported runtimes before any module source is
-- compiled. It intentionally uses only old-compatible syntax.

local function shim_error(message)
  io.stderr:write("require-lens: " .. message .. "\n")
  os.exit(2)
end

if _VERSION ~= "Lua 5.3" and _VERSION ~= "Lua 5.4" and _VERSION ~= "Lua 5.5" then
  shim_error("unsupported runtime " .. tostring(_VERSION)
    .. "; Require Lens supports stock Lua 5.3, 5.4 and 5.5")
end
if type(_G) == "table" and type(_G.jit) == "table" then
  shim_error("LuaJIT is outside the supported runtimes; "
    .. "--lua must name a standalone PUC Lua 5.3, 5.4 or 5.5 binary")
end
if math.maxinteger ~= 9223372036854775807 then
  shim_error("a 64-bit-integer build is required; this interpreter reports "
    .. tostring(math.maxinteger))
end
if type(arg) ~= "table" then
  shim_error("--lua must name a standalone PUC Lua interpreter (no arg table)")
end
if type(package) ~= "table"
  or type(package.path) ~= "string"
  or type(package.cpath) ~= "string"
  or type(package.config) ~= "string"
  or type(package.loaded) ~= "table"
  or type(package.preload) ~= "table"
  or type(package.searchers) ~= "table" then
  shim_error("--lua must name a standalone PUC Lua interpreter "
    .. "(required package state is missing or has the wrong type)")
end

local modules = {}
local cache = {}
local load_function = loadstring or load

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
