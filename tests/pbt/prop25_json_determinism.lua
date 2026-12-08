local render = require("render")
local factory = require("report_factory")
local util = require("util")

local function read_all(path)
  local handle = assert(io.open(path, "rb"))
  local data = handle:read("*a")
  handle:close()
  return data
end

return {
  name = "property 25: JSON and text rendering are deterministic",
  run = function(pbt, ctx)
    local generator = factory.generator(pbt)
    pbt.check("prop25", { generator }, 100, function(report)
      assert(render.json(report) == render.json(report), "JSON differs across renders")
      assert(render.text(report) == render.text(report), "text differs across renders")
    end)

    local first, second = os.tmpname(), os.tmpname()
    local base = "env -i LC_ALL=C PATH=/usr/bin:/bin " .. util.shellquote(ctx.lua_bin)
      .. " -- " .. util.shellquote(ctx.bundle) .. " --rl-suppressed= --lua "
      .. util.shellquote(ctx.lua_bin) .. " --format json math"
    local function ran(command)
      local ok, _, code = os.execute(command)
      return ok == true or ok == 0 or code == 0
    end
    assert(ran(base .. " >" .. util.shellquote(first) .. " 2>/dev/null"),
      "first CLI run failed")
    assert(ran(base .. " >" .. util.shellquote(second) .. " 2>/dev/null"),
      "second CLI run failed")
    local a, b = read_all(first), read_all(second)
    os.remove(first)
    os.remove(second)
    assert(a == b, "two identical CLI runs produced different JSON")
  end,
}
