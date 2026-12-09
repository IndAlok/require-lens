local resolver = require("resolver")
local rules = require("rules")
local elf = require("elf")
local fake = require("fake_platform")

local function header(e_type, machine)
  local function u16(value)
    local low, high = value % 256, math.floor(value / 256)
    return string.char(low, high)
  end
  return "\127ELF" .. string.char(2, 1, 1, 0) .. string.rep("\0", 8)
    .. u16(e_type or 3) .. u16(machine or 62)
end

local self_header = header()
local self_id = elf.identify(self_header)

local function dynsym_output()
  return table.concat({
    "Symbol table '.dynsym' contains 2 entries:",
    "   Num:    Value          Size Type    Bind   Vis      Ndx Name",
    "     0: 0000000000000000     0 NOTYPE  LOCAL  DEFAULT  UND ",
    "     1: 0000000000001000    10 FUNC    GLOBAL DEFAULT   10 luaopen_lpeg",
    "",
  }, "\n")
end

local value_gen = {
  pick = function(rng)
    local kind = rng:int(1, 5)
    if kind == 1 then return false end
    if kind == 2 then return true end
    if kind == 3 then return 42 end
    if kind == 4 then return "callable-looking" end
    return nil
  end,
  shrink = function() return { false } end,
}

return {
  name = "property 10: diagnosis never executes inspected code",
  run = function(pbt)
    pbt.check("prop10", { value_gen, value_gen, pbt.oneof({ "lua", "c" }) }, 150,
      function(loaded_value, preload_value, stage)
        local invocations = 0
        local function callable()
          invocations = invocations + 1
        end
        local function make_callable()
          return setmetatable({}, { __call = function() invocations = invocations + 1 end })
        end
        local path = stage == "lua" and "fixture/lpeg.lua" or "fixture/lpeg.so"
        local classes = {
          [path] = stage == "lua"
            and { kind = "regular", readable = true, blocks = false, size = 1 }
            or { kind = "regular", readable = true, blocks = false, size = 200 },
        }
        local adapter = fake.new({
          classes = classes,
          headers = { [path] = header(), ["/proc/self/exe"] = self_header },
          readelf = { [path] = { ok = true, status = 0, output = dynsym_output() } },
        })
        local ctx = {
          name = "lpeg", name_path = "lpeg", root_name = "lpeg", is_dotted = false,
          version = "Lua 5.4", path = stage == "lua" and path or "",
          cpath = stage == "c" and "fixture/?.so" or "",
          config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
          loaded = { lpeg = loaded_value == nil and make_callable() or loaded_value },
          preload = { lpeg = preload_value == nil and callable or preload_value },
          searchers_ok = true, executable = "/x",
        }
        local saved = {
          require = _G.require, dofile = _G.dofile, loadfile = _G.loadfile,
          load = _G.load, loadlib = package.loadlib,
        }
        local trap = function() error("inspected code executed a loader", 0) end
        _G.require, _G.dofile, _G.loadfile, _G.load = trap, trap, trap, trap
        package.loadlib = trap
        local ok, err = pcall(function()
          local resolution = resolver.resolve(ctx, adapter)
          rules.diagnose(ctx, resolution, adapter, { self_id = self_id })
        end)
        _G.require, _G.dofile, _G.loadfile, _G.load = saved.require, saved.dofile,
          saved.loadfile, saved.load
        package.loadlib = saved.loadlib
        assert(ok, tostring(err))
        assert(invocations == 0, "a loaded/preload value was called")
        for _, opened in ipairs(adapter.opens) do
          if opened.bytes ~= nil then
            assert(opened.bytes <= 20, "candidate read exceeded 20 bytes")
          end
        end
      end)
  end,
}
