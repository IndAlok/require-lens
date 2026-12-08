local util = require("util")
local render = require("render")
local factory = require("report_factory")

local function write_bytes(path, data)
  local handle = assert(io.open(path, "wb"))
  handle:write(data)
  handle:close()
end

return {
  name = "property 26: JSON is valid UTF-8 with reversible path bytes",
  run = function(pbt, ctx)
    local bytes_gen = pbt.bytes(30)
    local base_gen = factory.generator(pbt)
    pbt.check("prop26", { bytes_gen, bytes_gen, base_gen }, 200,
      function(raw_path, raw_executable, report)
        report.runtime.executable = raw_executable
        report.candidates = { { stage = "lua", path = raw_path, state = "selected" } }
        report.selected = { stage = "lua", path = raw_path }
        local escaped, invalid = util.json_escape(raw_path)
        assert(util.is_valid_utf8(escaped), "json_escape emitted invalid UTF-8")
        assert(invalid == (not util.is_valid_utf8(raw_path)),
          "json_escape invalid flag is wrong")
        local json = render.json(report)
        assert(util.is_valid_utf8(json), "rendered JSON is not valid UTF-8")

        local json_file = os.tmpname()
        local path_file = os.tmpname()
        local exec_file = os.tmpname()
        write_bytes(json_file, json)
        write_bytes(path_file, raw_path)
        write_bytes(exec_file, raw_executable)
        local command = "python3 "
          .. util.shellquote(ctx.repo .. "/tests/pbt/json_path_roundtrip.py") .. " "
          .. util.shellquote(json_file) .. " " .. util.shellquote(path_file) .. " "
          .. util.shellquote(exec_file)
        local ok = os.execute(command)
        os.remove(json_file)
        os.remove(path_file)
        os.remove(exec_file)
        assert(ok == true or ok == 0, "independent JSON round trip failed")
      end)
  end,
}
