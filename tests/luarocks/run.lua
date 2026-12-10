local repo = assert(arg[1])
local expected_path = assert(arg[2])
local expected_candidate = assert(arg[3])
local expected_value = assert(arg[4])

assert(_VERSION == "Lua 5.4", "fixture requires PUC Lua 5.4")
require("luarocks.loader")

local module = "rl_conflict"
local loader = assert(rawget(package.loaded, "luarocks.loader"))
local searchers = package.searchers or package.loaders
local luarocks_index
for index, searcher in ipairs(searchers) do
  if searcher == loader.luarocks_loader then
    luarocks_index = index
    break
  end
end
assert(luarocks_index ~= nil, "LuaRocks searcher was not registered")

local path_file = assert(package.searchpath(module, package.path))
assert(path_file == expected_path,
  "unexpected package.path file: " .. path_file)

local diagnostics = dofile(repo .. "/src/diagnostics.lua")
local adapter = dofile(repo .. "/examples/adapters/luarocks_loader.lua")
assert(diagnostics.register_adapter(adapter))
local inspected = assert(diagnostics.run_adapter(adapter.id, "inspect", {
  module = module,
}, { allow_execution = true })).data
assert(inspected.status == "candidate")
assert(inspected.file == expected_candidate,
  "unexpected manifest candidate: " .. tostring(inspected.file))
assert(inspected.rock == "lens-fixture")
assert(inspected.version == "2.0-1")
assert(inspected.loader_kind == "l")

local ok, values, trace, identity_restored = adapter.trace_require(
  diagnostics,
  module,
  { allow_execution = true, include_messages = true }
)
if ok == nil then error(values, 0) end
if not ok then error(values[1], 0) end
local value = values[1]
assert(identity_restored)
assert(values.n == 2, "Lua 5.4 require should preserve its loader-data return")
assert(value == expected_value,
  "unexpected loaded value: " .. tostring(value))
assert(values[2] == expected_path,
  "unexpected actual loader path: " .. tostring(values[2]))
assert(trace.active == false and trace.changed == 0)
assert(trace.restored >= 2, "trace wrappers were not fully restored")

local luarocks_result, delegated_result, loader_started, loader_finished
for _, item in ipairs(trace.events) do
  if item.module == module and item.kind == "searcher-result" then
    if item.searcher == luarocks_index then
      luarocks_result = item
    elseif item.outcome == "loader" then
      delegated_result = item
    end
  elseif item.module == module and item.searcher == luarocks_index then
    if item.kind == "loader-start" then loader_started = true end
    if item.kind == "loader-finish" then loader_finished = true end
  end
end
assert(luarocks_result and luarocks_result.outcome == "loader",
  "LuaRocks searcher did not return a loader")
assert(delegated_result,
  "trace did not capture LuaRocks delegation to the stock searcher")
assert(loader_started and loader_finished,
  "trace did not capture the delegated module loader")

assert(diagnostics.unregister_adapter(adapter.id))
io.write("package.path=", expected_value, "\n")
io.write("manifest=", inspected.rock, " ", inspected.version, "\n")
io.write("require=", value, "; traced LuaRocks delegation\n")
