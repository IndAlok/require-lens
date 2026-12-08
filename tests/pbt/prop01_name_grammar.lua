local resolver = require("resolver")
local rules = require("rules")

local function ref_valid(s)
  local n = #s
  if n == 0 or n > 255 then return false end
  local start = 1
  for i = 1, n + 1 do
    if i == n + 1 or s:byte(i) == 46 then
      if i == start then return false end
      if s:sub(start, i - 1):find("[^A-Za-z0-9_-]") then return false end
      start = i + 1
    end
  end
  return true
end

return {
  name = "property 01: module name grammar",
  run = function(pbt)
    pbt.check("prop01", { pbt.bytes(300) }, 200, function(s)
      local valid = ref_valid(s)
      local ok, err = resolver.validate_name(s)
      if valid then
        assert(ok == true, "valid name rejected: " .. string.format("%q", s))
        local ctx = {
          name = s, version = "Lua 5.4", executable = "/x", path = "", cpath = "",
          config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
          loaded = {}, preload = {}, searchers_ok = true,
        }
        local resolution = resolver.resolve(ctx, { classify = function()
          return { kind = "missing", blocks = false } end })
        local report = rules.diagnose(ctx, resolution, {}, {})
        assert(report.module == s, "module field changed")
      else
        assert(ok == nil, "invalid name accepted: " .. string.format("%q", s))
        assert(type(err) == "table" and type(err.offset) == "number")
        if #s <= 255 then
          for i = 1, #s do
            local b = s:byte(i)
          if b ~= 46 and not ((b >= 65 and b <= 90) or (b >= 97 and b <= 122)
            or (b >= 48 and b <= 57) or b == 95 or b == 45) then
              assert(err.offset == i, "wrong offending byte offset")
              break
            end
          end
        end
      end
    end)
  end,
}
