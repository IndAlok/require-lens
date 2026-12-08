local platform = require("platform")

local stat_kinds = {
  { mode = "81ed", kind = "regular" },
  { mode = "41ed", kind = "dir" },
  { mode = "11b6", kind = "fifo" },
  { mode = "c1b6", kind = "socket" },
  { mode = "21b6", kind = "chardev" },
  { mode = "61b6", kind = "blockdev" },
}
local open_outcomes = {
  { name = "success", err = nil },
  { name = "permission", err = "fixture: Permission denied" },
  { name = "absent", err = "fixture: No such file or directory" },
  { name = "notdir", err = "fixture: Not a directory" },
  { name = "loop", err = "fixture: Too many levels of symbolic links" },
  { name = "toolong", err = "fixture: File name too long" },
  { name = "other", err = "fixture: Input/output error" },
}

local function pipe_for(output, ok, how, code)
  return {
    read = function(_, n) return output:sub(1, n) end,
    close = function() return ok, how, code end,
  }
end

local function run_case(stat_kind, stat_ok, open_outcome)
  local open_calls = 0
  local adapter = platform.new({
    popen = function()
      if stat_ok then
        return pipe_for(stat_kind.mode .. " 123\n", true, "exit", 0)
      end
      return pipe_for("stat: cannot statx 'fixture': " .. (open_outcome.err or "Input/output error") .. "\n",
        false, "exit", 1)
    end,
    open = function()
      open_calls = open_calls + 1
      if open_outcome.err == nil then
        return { close = function() end }
      end
      return nil, open_outcome.err
    end,
  })
  adapter.probed = true
  adapter.stat_path = "/usr/bin/stat"
  return adapter:classify("fixture"), open_calls
end

local function expected_special(stat_kind, open_outcome)
  if stat_kind.kind == "fifo" or stat_kind.kind == "socket"
    or stat_kind.kind == "chardev" or stat_kind.kind == "blockdev" then
    return stat_kind.kind, true, 0
  end
  if stat_kind.kind ~= "regular" and stat_kind.kind ~= "dir" then
    return "uninspected", true, 0
  end
  if open_outcome.err == nil then
    return stat_kind.kind, false, 1
  end
  if open_outcome.name == "permission" then
    return "unreadable", true, 1
  end
  if open_outcome.name == "other" then
    return "uninspected", true, 1
  end
  return "uninspected", true, 1 -- changed between stat and open
end

return {
  name = "property 09: candidate classification is total",
  run = function(pbt)
    pbt.check("prop09", { pbt.int(1, #stat_kinds), pbt.int(1, #open_outcomes) }, 100,
      function(stat_index, open_index)
        local stat_kind = stat_kinds[stat_index]
        local outcome = open_outcomes[open_index]
        local class, open_calls = run_case(stat_kind, true, outcome)
        local expected_kind, expected_blocks, expected_opens = expected_special(stat_kind, outcome)
        assert(class.kind == expected_kind,
          stat_kind.kind .. "/" .. outcome.name .. " -> " .. class.kind)
        assert(class.blocks == expected_blocks, "blocks flag")
        assert(open_calls == expected_opens, "open call count " .. open_calls)
      end)

    for _, stat_kind in ipairs(stat_kinds) do
      for _, outcome in ipairs(open_outcomes) do
        local class, open_calls = run_case(stat_kind, true, outcome)
        local expected_kind, expected_blocks, expected_opens =
          expected_special(stat_kind, outcome)
        assert(class.kind == expected_kind and class.blocks == expected_blocks
          and open_calls == expected_opens, "exhaustive stat-success case")
      end
    end
    for _, outcome in ipairs(open_outcomes) do
      local class, opens = run_case(stat_kinds[1], false, outcome)
      assert(opens == 0, "stat failure must never trigger an open")
      if outcome.err == nil then
        assert(class.kind == "uninspected" and class.blocks, "unclassified stat failure")
      elseif outcome.name == "permission" then
        assert(class.kind == "unreadable" and class.blocks, "stat failure with EACCES")
      elseif outcome.name == "other" then
        assert(class.kind == "uninspected" and class.blocks, "stat failure with other error")
      else
        assert(class.kind == "missing" and not class.blocks, "stat failure with absent path")
      end
    end
  end,
}
