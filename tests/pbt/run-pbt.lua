-- Run one property file: lua run-pbt.lua PROPERTY_FILE
local repo = arg[1]
local property_file = arg[2]
if repo == nil or property_file == nil then
  io.stderr:write("usage: run-pbt.lua REPO PROPERTY_FILE\n")
  os.exit(2)
end
package.path = repo .. "/?.lua;" .. repo .. "/src/?.lua;" .. repo .. "/tests/?.lua;"
  .. repo .. "/tests/pbt/?.lua;" .. package.path
local pbt = dofile(repo .. "/tests/pbt/pbt.lua")
local property = dofile(property_file)
if type(property) ~= "table" or type(property.run) ~= "function" then
  io.stderr:write("property file must return {name, iterations, run}: " .. property_file .. "\n")
  os.exit(2)
end
local ctx = {
  repo = repo,
  launcher = repo .. "/bin/require-lens",
  bundle = repo .. "/build/require-lens.lua",
  src = repo .. "/src",
  deps = repo .. "/.deps",
  lua_bin = os.getenv("RL_LUA_BIN"),
}
local ok, err = pcall(property.run, pbt, ctx)
if not ok then
  io.stderr:write("FAIL " .. tostring(property.name) .. ": " .. tostring(err) .. "\n")
  os.exit(1)
end
print("PASS " .. tostring(property.name))
