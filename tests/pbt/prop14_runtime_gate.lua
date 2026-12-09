local FIELDS = { "arg", "path", "cpath", "config", "loaded", "preload", "searchers" }

local function read_file(path)
  local handle = assert(io.open(path, "rb"))
  local data = handle:read("*a")
  handle:close()
  return data
end

return {
  name = "property 14: runtime gate rejects exactly a missing/mis-typed field",
  run = function(pbt, ctx)
    local bundle_source = read_file(ctx.bundle)
    local expected_compile_count = 0
    for _ in bundle_source:gmatch("\ncompile_module%(") do
      expected_compile_count = expected_compile_count + 1
    end
    assert(expected_compile_count > 0, "bundle contains no embedded project modules")
    local real_searchers = package.searchers or package.loaders
    local real_load = load
    local real_loadstring = loadstring
    local real_setfenv = setfenv
    local real_os = os

    local function make_env(field, bad_value)
      local stderr_text, stdout_text = {}, {}
      local compile_count = 0
      local fake_io = {
        open = io.open, popen = io.popen,
        stderr = { write = function(_, text) stderr_text[#stderr_text + 1] = text end },
        stdout = { write = function(_, text) stdout_text[#stdout_text + 1] = text end },
      }
      local fake_os = {
        getenv = real_os.getenv,
        exit = function(code) error({ rl_exit = code }, 0) end,
      }
      local fake_package = {
        path = "", cpath = "", config = "/\n;\n?\n!\n-",
        loaded = {}, preload = {}, searchers = real_searchers,
      }
      local fake = {
        _VERSION = "Lua 5.4",
        math = math, string = string, table = table, debug = debug,
        io = fake_io, os = fake_os,
        arg = { "--lua", "/bin/true", "math" },
        package = fake_package,
        type = type, tostring = tostring, tonumber = tonumber,
        ipairs = ipairs, pairs = pairs, select = select,
        error = error, pcall = pcall, setmetatable = setmetatable, rawget = rawget,
        loadstring = nil,
      }
      fake.load = function(source, chunkname, mode)
        compile_count = compile_count + 1
        if _VERSION == "Lua 5.1" then
          local chunk, err = real_loadstring(source, chunkname)
          if chunk ~= nil then real_setfenv(chunk, fake) end
          return chunk, err
        end
        return real_load(source, chunkname, mode, fake)
      end
      fake._G = fake
      if field == "arg" then
        fake.arg = bad_value
      elseif field ~= nil then
        fake_package[field] = bad_value
      end
      return fake, function() return compile_count end,
        function() return table.concat(stderr_text), table.concat(stdout_text) end
    end

    local index_gen = pbt.int(1, #FIELDS)
    local value_gen = pbt.int(1, 5)
    pbt.check("prop14", { index_gen, value_gen }, 100, function(index, bad_index)
      local field = FIELDS[index]
      local string_field = field == "path" or field == "cpath" or field == "config"
      local bad_values = string_field and { false, 42, {}, function() end }
        or { false, 42, "wrong type", function() end }
      local bad_value = bad_values[bad_index]
      local env, compiled, output = make_env(field, bad_value)
      local chunk
      if _VERSION == "Lua 5.1" then
        chunk = assert(real_loadstring(bundle_source, "bundle"))
        real_setfenv(chunk, env)
      else
        chunk = assert(real_load(bundle_source, "bundle", "t", env))
      end
      local ok, err = pcall(chunk)
      local stderr_text = output()
      assert(not ok and type(err) == "table" and err.rl_exit == 2,
        "mis-typed " .. field .. " (case " .. bad_index .. ") was not rejected with exit 2")
      assert(compiled() == 0, "module source was compiled before the runtime gate")
      assert(stderr_text:find("standalone Lua interpreter", 1, true),
        "wrong rejection message for " .. field .. ": " .. stderr_text)
    end)

    local env, compiled = make_env(nil, nil)
    local chunk
    if _VERSION == "Lua 5.1" then
      chunk = assert(real_loadstring(bundle_source, "bundle"))
      real_setfenv(chunk, env)
    else
      chunk = assert(real_load(bundle_source, "bundle", "t", env))
    end
    local ok, err = pcall(chunk)
    assert(not ok and type(err) == "table" and err.rl_exit ~= nil,
      "well-typed runtime did not reach the CLI")
    assert(compiled() == expected_compile_count,
      "runtime gate compiled " .. compiled() .. " of " .. expected_compile_count
        .. " embedded project modules")
  end,
}
