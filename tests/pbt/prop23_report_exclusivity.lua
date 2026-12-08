local render = require("render")
local factory = require("report_factory")
local util = require("util")

local function codes_from_json(text)
  local codes = {}
  for code in text:gmatch('"code": "([A-Z_]+)"') do codes[#codes + 1] = code end
  table.sort(codes)
  return codes
end

local function codes_from_text(text)
  local codes = {}
  for code in text:gmatch("\n  %d+%. ([A-Z_]+)") do codes[#codes + 1] = code end
  table.sort(codes)
  return codes
end

local function assert_same_list(a, b)
  assert(#a == #b, "list length mismatch")
  for i = 1, #a do assert(a[i] == b[i], "list entry " .. i) end
end

return {
  name = "property 23: one report, one next step, renderer agreement",
  run = function(pbt, ctx)
    local generator = factory.generator(pbt)
    pbt.check("prop23", { generator }, 100, function(report)
      local json = render.json(report)
      local text = render.text(report)
      assert_same_list(codes_from_json(json), codes_from_text(text))
      assert(json:find('"outcome": "' .. report.outcome .. '"', 1, true))
      if report.selected == nil then
        assert(json:find('"selected": null', 1, true), "missing JSON null selection")
      else
        assert(json:find('"stage": "' .. report.selected.stage .. '"', 1, true))
        if report.selected.path ~= nil then
          assert(text:find(util.to_display(report.selected.path), 1, true),
            "text did not show the selected path")
        end
      end
      local _, next_steps = text:gsub("\nNext step:", "\n")
      assert(next_steps == 1, "text did not end with exactly one next step")
      assert(text:sub(-#("Next step: ") - 1) ~= "", "empty next step")
    end)

    local out = os.tmpname()
    local err = os.tmpname()
    local command = "env -i LC_ALL=C PATH=/usr/bin:/bin "
      .. util.shellquote(ctx.lua_bin) .. " -- " .. util.shellquote(ctx.bundle)
      .. " --rl-suppressed= --lua " .. util.shellquote(ctx.lua_bin)
      .. " --format json math >" .. util.shellquote(out)
      .. " 2>" .. util.shellquote(err)
    local ok = os.execute(command)
    assert(ok == true or ok == 0, "real CLI invocation failed")
    local handle = assert(io.open(out, "rb"))
    local stdout_text = handle:read("*a")
    handle:close()
    handle = assert(io.open(err, "rb"))
    local stderr_text = handle:read("*a")
    handle:close()
    os.remove(out)
    os.remove(err)
    assert(stderr_text == "", "usage/runtime/tool error leaked to stderr")
    assert(stdout_text:sub(1, 1) == "{", "stdout is not one JSON report")
    local _, objects = stdout_text:gsub("\n}\n", "\n")
    assert(objects == 1, "stdout did not contain exactly one report object")
  end,
}
