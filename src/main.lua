-- CLI entry point and report assembly. Everything is computed in memory
-- before the single report write; usage/runtime/tool failures use exit 2.

local util = require("util")
local runtime_caps = require("runtime")
local platform = require("platform")
local portable = require("portable")
local resolver = require("resolver")
local elf = require("elf")
local rules = require("rules")
local render = require("render")
local dependency_graph = require("dependency_graph")

local native_graph = require("native_graph")

local M = {}
M.VERSION = "unknown"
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
    "Usage: require-lens --lua /absolute/path/to/lua [--format text|json] [--dependency-graph] [--dependency-graph-depth 1|2|3] MODULE",
    "",
    "Explain how a fresh stock Lua process would resolve one module.",
    "",
    "Options:",
    "  --lua PATH       Trusted standalone PUC Lua 5.1-5.5 or LuaJIT 2.1 (required)",
    "  --format FORMAT  text (default) or json",
    "  --redact        redact paths and recognized secret values before sharing",
    "  --native-dependencies  inspect native dependency candidates without loading them",
    "  --source-dependencies  list literal require calls in the selected source file",
    "  --dependency-graph  resolve direct literal require calls from the selected source",
    "  --dependency-graph-depth N  opt in to a recursive graph, with maximum depth 1-3",
    "  -h, --help       Show this help and exit 0",
    "      --version    Show the version and exit 0",
    "  --               End options; the next argument is the module name",
    "",
    "--lua must be a trusted standalone Lua binary on Linux. Never pass an",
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

  local options = { format = "text", lua = nil, redact = false,
    source_dependencies = false, dependency_graph = false,
    dependency_graph_depth = nil }
  local seen = {}
  local operands = {}
  local i = 1
  local options_done = false
  while i <= #args do
    local arg = args[i]
    if not options_done and arg == "--" then
      options_done = true
    elseif not options_done and arg == "--redact" then
      if seen["--redact"] then
        util.fail("usage", "option --redact was given more than once")
      end
      seen["--redact"] = true
      options.redact = true
    elseif not options_done and arg == "--native-dependencies" then
      if seen[arg] then util.fail("usage", "option --native-dependencies was given more than once") end
      seen[arg], options.native_dependencies = true, true
    elseif not options_done and arg == "--source-dependencies" then
      if seen["--source-dependencies"] then
        util.fail("usage", "option --source-dependencies was given more than once")
      end
      seen["--source-dependencies"] = true
      options.source_dependencies = true
    elseif not options_done and arg == "--dependency-graph" then
      if seen["--dependency-graph"] then
        util.fail("usage", "option --dependency-graph was given more than once")
      end
      seen["--dependency-graph"] = true
      options.dependency_graph = true
      options.source_dependencies = true
    elseif not options_done and (arg == "--lua" or arg == "--format"
        or arg == "--dependency-graph-depth") then
      if seen[arg] then
        util.fail("usage", "option " .. arg .. " was given more than once")
      end
      seen[arg] = true
      local value = args[i + 1]
      if value == nil or value == "--" then
        util.fail("usage", "option " .. arg .. " requires a value")
      end
      local key = arg:sub(3)
      if key == "dependency-graph-depth" then key = "dependency_graph_depth" end
      options[key] = value
      if key == "dependency_graph_depth" then
        options.dependency_graph = true
        options.source_dependencies = true
      end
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
        else
          matched, value = option_value(arg, "--dependency-graph-depth")
          if matched then
            if seen["--dependency-graph-depth"] then
              util.fail("usage", "option --dependency-graph-depth was given more than once")
            end
            seen["--dependency-graph-depth"] = true
            if value == "" then
              util.fail("usage", "option --dependency-graph-depth requires a value")
            end
            options.dependency_graph_depth = value
            options.dependency_graph = true
            options.source_dependencies = true
          elseif arg:sub(1, 1) == "-" then
            util.fail("usage", "unknown option '" .. arg .. "'")
          else
            operands[#operands + 1] = arg
          end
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
  if options.dependency_graph_depth ~= nil then
    if not options.dependency_graph_depth:match("^[1-3]$") then
      util.fail("usage", "--dependency-graph-depth must be 1, 2, or 3")
    end
    options.dependency_graph_depth = tonumber(options.dependency_graph_depth)
  end
  if options.native_dependencies and options.source_dependencies then
    util.fail("usage", "--native-dependencies cannot be combined with source dependency options")
  end
  if #operands == 0 then
    util.fail("usage", "exactly one module name is required per diagnosis")
  elseif #operands > 1 then
    util.fail("usage", "exactly one module name is required; extra operands: "
      .. table.concat(operands, ", ", 2))
  end
  return {
    action = "diagnose", lua = options.lua, format = options.format,
    redact = options.redact,
    native_dependencies = options.native_dependencies,
    source_dependencies = options.source_dependencies,
    dependency_graph = options.dependency_graph,
    dependency_graph_depth = options.dependency_graph_depth,
    recursive_dependency_graph = seen["--dependency-graph-depth"] == true,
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

  local global_table = type(_G) == "table" and _G or {}
  local profile, profile_err = runtime_caps.detect(_VERSION, rawget(global_table, "jit"), math)
  if profile == nil then
    util.fail("runtime", profile_err)
  end
  local string_table = rawget(global_table, "string")
  local dump = type(string_table) == "table" and rawget(string_table, "dump") or nil
  local bytecode_reference = nil
  if type(dump) == "function" then
    local dump_ok, dumped = pcall(dump, function() return true end)
    if dump_ok and type(dumped) == "string" then bytecode_reference = dumped end
  end
  local package_table = rawget(global_table, "package")
  if type(package_table) ~= "table" then
    util.fail("runtime", "--lua must provide the standard package library")
  end
  local path_value = rawget(package_table, "path")
  local cpath_value = rawget(package_table, "cpath")
  local config_value = rawget(package_table, "config")
  local loaded_value = rawget(package_table, "loaded")
  local preload_value = rawget(package_table, "preload")
  local searchers = rawget(package_table, profile.searchers_field)
  if type(searchers) ~= "table" then
    util.fail("runtime", "--lua must name a supported standalone Lua interpreter "
      .. "(package." .. profile.searchers_field .. " is not a table)")
  end
  local debug_table = rawget(global_table, "debug")
  local getinfo = type(debug_table) == "table" and rawget(debug_table, "getinfo") or nil
  local searchers_ok = true
  for index = 1, profile.stock_searcher_count do
    local searcher = rawget(searchers, index)
    if type(searcher) == "function" and type(getinfo) == "function" then
      local ok, info = pcall(getinfo, searcher, "S")
      if not ok or type(info) ~= "table" or rawget(info, "what") ~= "C" then
        searchers_ok = false
      end
    else
      searchers_ok = false
    end
  end
  if rawget(searchers, profile.stock_searcher_count + 1) ~= nil then searchers_ok = false end
  local ffi_available = nil
  if profile.family == "LuaJIT" then
    ffi_available = (type(loaded_value) == "table" and rawget(loaded_value, "ffi") ~= nil
      and rawget(loaded_value, "ffi") ~= false)
      or (type(preload_value) == "table"
        and type(rawget(preload_value, "ffi")) == "function")
  end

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
    profile = profile,
    executable = parsed.lua,
    path = path_value,
    cpath = cpath_value,
    config = config,
    loaded = loaded_value,
    preload = preload_value,
    searchers_ok = searchers_ok,
    template_budget = platform.BUDGET.templates_per_stage,
    path_budget = platform.BUDGET.candidate_path_bytes,
    source_dependencies = parsed.source_dependencies,
    dependency_graph = parsed.dependency_graph,
  }
  ctx.name_path = resolver.to_path(ctx.name, config.dirsep)
  ctx.is_dotted = ctx.name:find(".", 1, true) ~= nil
  ctx.root_name = ctx.name:match("^([^.]+)")

  local adapter, self_id, identity_limit
  if portable_mode then
    adapter = portable.new()
    self_id = elf.identify(adapter:read_header(parsed.lua))
  else
    local bundle_path = rawget(raw_args, 0)
    local source_probe_path = nil
    if type(bundle_path) == "string" and bundle_path ~= "" then
      local directory = bundle_path:match("^(.*[/])") or "./"
      source_probe_path = directory .. "compile-probe.lua"
    end
    adapter = platform.new({ getenv = env, open = io_tables.open or io.open,
      popen = io_tables.popen or io.popen, source_probe_path = source_probe_path })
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

    local matches = adapter:matches_executable(parsed.lua)
    if matches == false then
      identity_limit = "The --lua path '" .. parsed.lua .. "' is not the program running "
        .. "this diagnosis (/proc/self/exe differs by device and inode). Pass the "
        .. "interpreter binary itself, not a wrapper or project executable."
    elseif matches == nil then
      identity_limit = "The --lua path could not be matched to the running interpreter "
        .. "by device and inode."
    end

  end

  local runtime = {
    executable = parsed.lua,
    version = _VERSION,
    runtime_name = profile.runtime_name or _VERSION,
    family = profile.family,
    implementation = profile.implementation,
    minor = profile.minor,
    integer_representation = profile.integer_representation,
    searchers_field = profile.searchers_field,
    init_suppressed = init_suppressed,
    self_id = self_id,
    identity_limit = identity_limit,
    non_x86_limit = self_machine_limit(self_id),
    init_hook_limit = init_hook_limit,
    bytecode_reference = bytecode_reference,
    ffi_available = ffi_available,
  }

  local resolution = resolver.resolve(ctx, adapter)
  if resolution.fatal ~= nil then
    util.fail("tool", "required inspection operation failed: " .. tostring(resolution.fatal))
  end
  if parsed.native_dependencies then
    local graph = native_graph.build(ctx, resolution, adapter, self_id, env("LD_LIBRARY_PATH"), parsed.redact)
    io_tables.stdout:write(native_graph.render(graph, parsed.format))
    return graph.status == "inspected" and 0 or 3
  end
  local report = rules.diagnose(ctx, resolution, adapter, runtime)
  if parsed.dependency_graph then
    if parsed.recursive_dependency_graph then
      report.schema_version = 4
      report.dependency_graph = dependency_graph.build(ctx, resolution, adapter, report,
        runtime, parsed.dependency_graph_depth, true)
    else
      report.schema_version = 3
      report.dependency_graph = dependency_graph.build(ctx, resolution, adapter, report)
    end
  end
  if parsed.redact then
    local redacted, redact_err = render.redact(report, {
      home = env("HOME"), userprofile = env("USERPROFILE"),
      cwd = env("PWD"), interpreter = parsed.lua,
    })
    if redacted == nil then util.fail("tool", redact_err) end
    report = redacted
  end
  local output = parsed.format == "json" and render.json(report) or render.text(report)
  io_tables.stdout:write(output)
  if report.outcome == "located" then return 0 end
  if report.outcome == "blocked" then return 1 end
  return 3
end

return M
