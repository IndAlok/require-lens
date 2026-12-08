-- Shared random Report generator for renderer properties.

local M = {}

local CODES = {
  "ALREADY_LOADED", "PRELOADED", "LUA_FILE", "C_FILE", "SHADOWED", "NO_MATCH",
  "DIRECTORY_MATCH", "ELF_MISMATCH", "ENTRY_UNCONFIRMED", "ABI_IMPORT_HINT",
  "INSPECTION_LIMIT",
}
local PATHS = {
  "./a.lua", "./dir/b.so", "/opt/lua 5.4/x.so", "plain", "with'quote", "tab\tpath",
}

function M.generator(pbt, path_gen)
  path_gen = path_gen or pbt.oneof(PATHS)
  return {
    pick = function(rng)
      local report = {
        schema_version = 1,
        module = rng:pick({ "lpeg", "a.b", "x-y" }),
        runtime = {
          executable = rng:pick({ "/usr/bin/lua5.4", "/opt/lua 5.4/bin/lua" }),
          version = rng:pick({ "Lua 5.3", "Lua 5.4", "Lua 5.5" }),
          model = "fresh-stock",
          init_suppressed = {},
        },
        outcome = rng:pick({ "located", "blocked", "uncertain" }),
        selected = nil,
        candidates = {},
        findings = {},
        limits = {},
      }
      if rng:int(0, 2) == 0 then
        report.runtime.init_suppressed = { "LUA_INIT", "LUA_INIT_5_4" }
      end
      local selection_kind = rng:int(0, 3)
      if selection_kind == 1 then
        report.selected = { stage = rng:pick({ "loaded", "preload" }) }
      elseif selection_kind >= 2 then
        report.selected = {
          stage = rng:pick({ "lua", "c", "croot" }), path = path_gen.pick(rng),
        }
      end
      for _ = 1, rng:int(0, 5) do
        report.candidates[#report.candidates + 1] = {
          stage = rng:pick({ "lua", "c", "croot" }),
          path = path_gen.pick(rng),
          state = rng:pick({ "missing", "unreadable", "selected", "shadowed",
            "provisional", "uninspected" }),
        }
      end
      for _ = 1, rng:int(0, 5) do
        report.findings[#report.findings + 1] = {
          code = rng:pick(CODES),
          confidence = rng:pick({ "observed", "likely" }),
          evidence = rng:pick({ "evidence one", "evidence two", "path ./a.lua" }),
          action = rng:pick({ "do one", "do two", "do three" }),
        }
      end
      for _ = 1, rng:int(0, 3) do
        report.limits[#report.limits + 1] = rng:pick({ "limit one", "limit two" })
      end
      if #report.findings > 0 then
        report.primary = report.findings[rng:int(1, #report.findings)].code
      end
      return report
    end,
    shrink = function()
      return { {
        schema_version = 1, module = "x",
        runtime = { executable = "/x", version = "Lua 5.4", model = "fresh-stock",
          init_suppressed = {} },
        outcome = "located", selected = nil, candidates = {}, findings = {}, limits = {},
      } }
    end,
  }
end

M.CODES = CODES
M.PATHS = PATHS
return M
