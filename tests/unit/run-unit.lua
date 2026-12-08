local repo = arg[1]
if repo == nil then
  io.stderr:write("usage: run-unit.lua REPO\n")
  os.exit(2)
end
package.path = repo .. "/?.lua;" .. repo .. "/src/?.lua;" .. repo .. "/tests/?.lua;"
  .. package.path
dofile(repo .. "/tests/unit/unit_tests.lua")
