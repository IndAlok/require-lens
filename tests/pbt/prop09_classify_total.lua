local platform = require("platform")

local stat_kinds = {
  { mode = "81ed", kind = "regular" },
  { mode = "41ed", kind = "dir" },
  { mode = "11b6", kind = "fifo" },
  { mode = "c1b6", kind = "socket" },
  { mode = "21b6", kind = "chardev" },
  { mode = "61b6", kind = "blockdev" },
}
local access_outcomes = {
  { name = "success", output = "readable\n" },
  { name = "permission", output = "unreadable\n" },
  { name = "other", output = "unexpected\n" },
}

local function pipe_for(output, status)
  output = output .. "\0" .. string.format("%03d", status)
  return {
    read = function(_, n) return output:sub(1, n) end,
    close = function() return true, "exit", 0 end,
  }
end

local function run_case(stat_kind, stat_ok, access_outcome)
  local open_calls = 0
  local adapter = platform.new({
    popen = function(command)
      if command:find("test -r", 1, true) then
        return pipe_for(access_outcome.output, 0)
      elseif stat_ok then
        return pipe_for(stat_kind.mode .. "|123|identity\n", 0)
      end
      return pipe_for("stat: cannot statx 'fixture': Permission denied\n",
        1)
    end,
    open = function()
      open_calls = open_calls + 1
      return nil, "unexpected direct open"
    end,
  })
  adapter.probed = true
  adapter.stat_path = "/usr/bin/stat"
  return adapter:classify("fixture"), open_calls
end

local function expected_special(stat_kind, access_outcome)
  if stat_kind.kind == "fifo" or stat_kind.kind == "socket"
    or stat_kind.kind == "chardev" or stat_kind.kind == "blockdev" then
    return stat_kind.kind, true, 0
  end
  if stat_kind.kind ~= "regular" and stat_kind.kind ~= "dir" then
    return "uninspected", true, 0
  end
  if access_outcome.name == "success" then return stat_kind.kind, false, 0 end
  if access_outcome.name == "permission" then return "unreadable", true, 0 end
  return "uninspected", true, 0
end

return {
  name = "property 09: candidate classification is total",
  run = function(pbt)
    pbt.check("prop09", { pbt.int(1, #stat_kinds), pbt.int(1, #access_outcomes) }, 100,
      function(stat_index, access_index)
        local stat_kind = stat_kinds[stat_index]
        local outcome = access_outcomes[access_index]
        local class, open_calls = run_case(stat_kind, true, outcome)
        local expected_kind, expected_blocks, expected_opens = expected_special(stat_kind, outcome)
        assert(class.kind == expected_kind,
          stat_kind.kind .. "/" .. outcome.name .. " -> " .. class.kind)
        assert(class.blocks == expected_blocks, "blocks flag")
        assert(open_calls == expected_opens, "open call count " .. open_calls)
      end)

    for _, stat_kind in ipairs(stat_kinds) do
      for _, outcome in ipairs(access_outcomes) do
        local class, open_calls = run_case(stat_kind, true, outcome)
        local expected_kind, expected_blocks, expected_opens =
          expected_special(stat_kind, outcome)
        assert(class.kind == expected_kind and class.blocks == expected_blocks
          and open_calls == expected_opens, "exhaustive stat-success case")
      end
    end
    for _, outcome in ipairs(access_outcomes) do
      local class, opens = run_case(stat_kinds[1], false, outcome)
      assert(opens == 0, "stat failure must never trigger an open")
      assert(class.kind == "unreadable" and class.blocks,
        "stat permission error should be reported as unreadable")
    end
  end,
}
