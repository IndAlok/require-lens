-- CLI entry point and report assembly. Everything is computed in memory
-- before the single report write; usage/runtime/tool failures use exit 2.

local util = require("util")
local platform = require("platform")
local portable = require("portable")
local resolver = require("resolver")
local elf = require("elf")
local rules = require("rules")
local render = require("render")

local M = {}
M.VERSION = "1.0.0"
M.PROGRAM = "require-lens"

local INIT_NAMES = {
  "LUA_INIT",
  "LUA_INIT_5_0", "LUA_INIT_5_1", "LUA_INIT_5_2", "LUA_INIT_5_3",
  "LUA_INIT_5_4", "LUA_INIT_5_5", "LUA_INIT_5_6", "LUA_INIT_5_7",
  "LUA_INIT_5_8", "LUA_INIT_5_9",
}
M.INIT_NAMES = INIT_NAMES

local INIT_SET = {}
for _, name in ipairs(INIT_NAMES) do INIT_SET[name] = true end

function M.usage()
  return table.concat({
    "Usage: require-lens --lua /absolute/path/to/lua [--format text|json] MODULE",
    "",
    "Explain how a fresh stock Lua process would resolve one module.",
    "",
    "Options:",
    "  --lua PATH       Trusted standalone PUC Lua 5.3/5.4/5.5 interpreter (required)",
    "  --format FORMAT  text (default) or json",
    "  -h, --help       Show this help and exit 0",
    "      --version    Show the version and exit 0",
    "  --               End options; the next argument is the module name",
    "",
    "--lua must be a trusted standalone PUC binary on Linux. Never pass an",
    "application such as Neovim, an arbitrary wrapper, or a project executable.",
    "V1 describes a fresh CLI process; it does not inspect a running application.",
  }, "\n") .. "\n"
end

function M.version_line(version)
  return M.PROGRAM .. " " .. (version or M.VERSION) .. "\n"
end

local function split_commas(value)
  local result = {}
  if value == nil or value == "" then return result end
  for item in (value .. ","):gmatch("(.-),") do
    result[#result + 1] = item
  end
  return result
end

local function option_value(arg, name)
  local prefix = name .. "="
  if arg:sub(1, #prefix) == prefix then
    return true, arg:sub(#prefix + 1)
  end
  return false, nil
end

local function parse_args(raw)
  local args = {}
  for i = 1, #raw do args[i] = raw[i] end
  local internal_suppressed = nil
  if args[1] ~= nil and args[1]:sub(1, 15) == "--rl-suppressed" then
    local eq = args[1]:find("=", 1, true)
    if eq ~= nil then
      internal_suppressed = split_commas(args[1]:sub(eq + 1))
      table.remove(args, 1)
    end
  end

  local help_seen, version_seen = false, false
  local stop = false
  for _, arg in ipairs(args) do
    if not stop then
      if arg == "--" then
        stop = true
      elseif arg == "-h" or arg == "--help" then
        help_seen = true
      elseif arg == "--version" then
        version_seen = true
      end
    end
  end
  if help_seen then return { action = "help", internal_suppressed = internal_suppressed } end
  if version_seen then return { action = "version", internal_suppressed = internal_suppressed } end

  local options = { format = "text", lua = nil }
  local seen = {}
  local operands = {}
  local i = 1
  local options_done = false
  while i <= #args do
    local arg = args[i]
    if not options_done and arg == "--" then
      options_done = true
    elseif not options_done and (arg == "--lua" or arg == "--format") then
      if seen[arg] then
        util.fail("usage", "option " .. arg .. " was given more than once")
      end
      seen[arg] = true
      local value = args[i + 1]
      if value == nil or value == "--" then
        util.fail("usage", "option " .. arg .. " requires a value")
      end
      options[arg:sub(3)] = value
      i = i + 1
    elseif not options_done then
      local matched, value = option_value(arg, "--lua")
      if matched then
        if seen["--lua"] then util.fail("usage", "option --lua was given more than once") end
        seen["--lua"] = true
        if value == "" then util.fail("usage", "option --lua requires a value") end
        options.lua = value
      else
        matched, value = option_value(arg, "--format")
        if matched then
          if seen["--format"] then
            util.fail("usage", "option --format was given more than once")
          end
          seen["--format"] = true
          if value == "" then util.fail("usage", "option --format requires a value") end
          options.format = value
        elseif arg:sub(1, 1) == "-" then
          util.fail("usage", "unknown option '" .. arg .. "'")
        else
          operands[#operands + 1] = arg
        end
      end
    else
      operands[#operands + 1] = arg
    end
    i = i + 1
  end

  if options.lua == nil then
    util.fail("usage", "missing required option --lua (an absolute interpreter path)")
  end
  if options.format ~= "text" and options.format ~= "json" then
    util.fail("usage", "invalid --format '" .. options.format
      .. "'; accepted values are 'text' and 'json'")
  end
  if #operands == 0 then
    util.fail("usage", "exactly one module name is required per diagnosis")
  elseif #operands > 1 then
    util.fail("usage", "exactly one module name is required; extra operands: "
      .. table.concat(operands, ", ", 2))
  end
  return {
    action = "diagnose", lua = options.lua, format = options.format,
    module = operands[1], internal_suppressed = internal_suppressed,
  }
end
M.parse_args = parse_args

local function init_environment(env)
  local result = {}
  for _, name in ipairs(INIT_NAMES) do
    if env(name) ~= nil then result[#result + 1] = name end
  end
  return result
end

local function self_machine_limit(self_id)
  if self_id ~= nil and self_id.kind == "ok" and self_id.e_machine ~= elf.EM_X86_64 then
    return "The running interpreter is " .. elf.machine_name(self_id.e_machine)
      .. ", outside the verified x86-64 release matrix; static checks still ran."
  end
  return nil
end

function M.run(raw_args, env, io_tables, version)
  version = version or M.VERSION
  env = env or os.getenv
  io_tables = io_tables or io
  raw_args = raw_args or {}
  local portable_mode = raw_args[1] == "--rl-portable"
  if portable_mode then table.remove(raw_args, 1) end
  local parsed = parse_args(raw_args)
  if parsed.action == "help" then
    io_tables.stdout:write(M.usage())
    return 0
  elseif parsed.action == "version" then
    io_tables.stdout:write(M.version_line(version))
    return 0
  end

  local ok_name, name_err = resolver.validate_name(parsed.module)
  if not ok_name then
    util.fail("usage", "invalid module name: " .. name_err.message)
  end

  local init_suppressed = parsed.internal_suppressed
  local init_hook_limit = nil
  if init_suppressed == nil then
    init_suppressed = {}
    if #init_environment(env) > 0 then
      init_hook_limit = "The bundle was started without the Require Lens launcher, so "
        .. "a Lua init hook may have run before this diagnosis; the result may not be "
        .. "a fresh stock process."
    end
  else
    local clean = {}
    for _, name in ipairs(init_suppressed) do
      if INIT_SET[name] then clean[#clean + 1] = name end
    end
    init_suppressed = clean
  end

  local path_value, cpath_value = package.path, package.cpath
  local config_value = package.config
  local loaded_value, preload_value = package.loaded, package.preload
  if type(package.searchers) ~= "table" then
    util.fail("runtime", "--lua must name a standalone PUC Lua interpreter "
      .. "(package.searchers is not a table)")
  end
  local searchers_ok = true
  for index = 1, 4 do
    local searcher = package.searchers[index]
    if type(searcher) ~= "function" then
      searchers_ok = false
    else
      local info = debug.getinfo(searcher, "S")
      if info == nil or info.what ~= "C" then searchers_ok = false end
    end
  end
  if package.searchers[5] ~= nil then searchers_ok = false end

  local config, config_err = resolver.parse_config(config_value)
  if config == nil then
    util.fail("runtime", "unsupported package.config: " .. config_err)
  end
  if not portable_mode and config.dirsep ~= "/" then
    util.fail("runtime", "only Linux path conventions are supported "
      .. "(package.config directory separator is '" .. config.dirsep .. "')")
  end

  local ctx = {
    name = parsed.module,
    version = _VERSION,
    executable = parsed.lua,
    path = path_value,
    cpath = cpath_value,
    config = config,
    loaded = loaded_value,
    preload = preload_value,
    searchers_ok = searchers_ok,
    template_budget = platform.BUDGET.templates_per_stage,
    path_budget = platform.BUDGET.candidate_path_bytes,
  }
  ctx.name_path = resolver.to_path(ctx.name, config.dirsep)
  ctx.is_dotted = ctx.name:find(".", 1, true) ~= nil
  ctx.root_name = ctx.name:match("^([^.]+)")

  local adapter, self_id, identity_limit
  if portable_mode then
    adapter = portable.new()
  else
    adapter = platform.new({ getenv = env, open = io_tables.open or io.open,
      popen = io_tables.popen or io.popen })
    local tools_ok, tool_err = adapter:probe_tools()
    if not tools_ok then
      if tool_err.popen then
        util.fail("runtime", tool_err.message)
      end
      util.fail("tool", tool_err.message .. "; searched "
        .. table.concat(tool_err.dirs, ":") .. "; install " .. tool_err.package
        .. " or set REQUIRE_LENS_TOOL_PATH")
    end

    local self_header, self_err = adapter:read_self_header()
    if self_header ~= nil then
      self_id = elf.identify(self_header)
    else
      self_id = { kind = "unreadable", reason = self_err }
    end

    local requested_identity = adapter:stat_identity(parsed.lua)
    local self_pid = adapter:self_pid()
    local self_identity = nil
    if self_pid ~= nil then
      self_identity = adapter:stat_identity("/proc/" .. self_pid .. "/exe")
    end
    if requested_identity ~= nil and self_identity ~= nil then
      if requested_identity.dev ~= self_identity.dev
        or requested_identity.ino ~= self_identity.ino then
        identity_limit = "The --lua path '" .. parsed.lua .. "' is not the program running "
          .. "this diagnosis (/proc/self/exe differs by device and inode). Pass the "
          .. "interpreter binary itself, not a wrapper or project executable."
      end
    end

  end

  local runtime = {
    executable = parsed.lua,
    version = _VERSION,
    init_suppressed = init_suppressed,
    self_id = self_id,
    identity_limit = identity_limit,
    non_x86_limit = self_machine_limit(self_id),
    init_hook_limit = init_hook_limit,
  }

  local resolution = resolver.resolve(ctx, adapter)
  if resolution.fatal ~= nil then
    util.fail("tool", "required inspection operation failed: " .. tostring(resolution.fatal))
  end
  local report = rules.diagnose(ctx, resolution, adapter, runtime)
  local output = parsed.format == "json" and render.json(report) or render.text(report)
  io_tables.stdout:write(output)
  if report.outcome == "located" then return 0 end
  if report.outcome == "blocked" then return 1 end
  return 3
end

return M
