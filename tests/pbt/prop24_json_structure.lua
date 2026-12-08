local render = require("render")
local factory = require("report_factory")
local util = require("util")

local CODE_ORDER = {
  ALREADY_LOADED = 1, PRELOADED = 2, LUA_FILE = 3, C_FILE = 4, SHADOWED = 5,
  NO_MATCH = 6, DIRECTORY_MATCH = 7, ELF_MISMATCH = 8, ENTRY_UNCONFIRMED = 9,
  ABI_IMPORT_HINT = 10, INSPECTION_LIMIT = 11,
}

local function assert_order(text, keys)
  local previous = 0
  for _, key in ipairs(keys) do
    local position = text:find('"' .. key .. '":', 1, true)
    assert(position ~= nil, "missing key " .. key)
    assert(position > previous, "key out of order: " .. key)
    previous = position
  end
end

return {
  name = "property 24: JSON schema structure and deterministic ordering",
  run = function(pbt)
    local generator = factory.generator(pbt)
    pbt.check("prop24", { generator }, 150, function(report)
      local json = render.json(report)
      assert_order(json, {
        "schema_version", "module", "runtime", "outcome", "selected",
        "candidates", "findings", "limits",
      })
      local runtime_start = json:find('"runtime": {', 1, true)
      local runtime_end = json:find("\n  },", runtime_start, true)
      assert_order(json:sub(runtime_start, runtime_end), {
        "executable", "version", "model", "init_suppressed",
      })

      local codes = {}
      for code in json:gmatch('"code": "([A-Z_]+)"') do codes[#codes + 1] = code end
      for i = 2, #codes do
        local previous = CODE_ORDER[codes[i - 1]] or 99
        local current = CODE_ORDER[codes[i]] or 99
        assert(previous <= current, "findings out of canonical order")
      end

      local index = 0
      for stage, encoded_path, state in json:gmatch(
        '"stage": "([^"]+)",%s*"path": "([^"]*)",%s*"state": "([^"]+)"') do
        index = index + 1
        local candidate = report.candidates[index]
        assert(candidate ~= nil, "extra candidate in JSON")
        assert(stage == candidate.stage and state == candidate.state, "candidate order")
        local expected = util.json_escape(candidate.path)
        assert(encoded_path == expected, "candidate path order or escaping")
      end
      assert(index == #report.candidates, "candidate count mismatch")

      if #report.candidates == 0 then
        assert(json:find('"candidates": []', 1, true), "empty candidates not []")
      end
      if #report.findings == 0 then
        assert(json:find('"findings": []', 1, true), "empty findings not []")
      end
      if #report.limits == 0 then
        assert(json:find('"limits": []', 1, true), "empty limits not []")
      end
      for _, forbidden in ipairs({ "timestamp", "duration", "pid", "hostname" }) do
        assert(json:find('"' .. forbidden .. '"', 1, true) == nil,
          "forbidden field " .. forbidden)
      end
    end)
  end,
}
