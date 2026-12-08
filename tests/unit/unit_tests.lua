-- Fixed-example unit tests for Require Lens. Run via run-unit.lua.

local util = require("util")
local platform = require("platform")
local resolver = require("resolver")
local elf = require("elf")
local rules = require("rules")
local render = require("render")
local fake = require("fake_platform")

local T = {}
local tests = {}

function T.test(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

local function eq(actual, expected, label)
  assert(actual == expected, (label or "value") .. ": expected "
    .. tostring(expected) .. ", got " .. tostring(actual))
end

local function header(class, enc, ident_version, e_type, machine)
  local endian = enc == 1 and "<" or ">"
  return "\127ELF" .. string.char(class, enc, ident_version, 0) .. string.rep("\0", 8)
    .. string.pack(endian .. "I2I2", e_type, machine)
end

T.test("U01 util.shellquote fixed hostile strings", function()
  eq(util.shellquote("plain"), "'plain'")
  eq(util.shellquote("a'b"), "'a'\\''b'")
  eq(util.unhex(util.hex("a\0b\255")), "a\0b\255")
end)

T.test("U02 util JSON escaping and UTF-8", function()
  local escaped, invalid = util.json_escape("a\1b\"c\\d")
  eq(escaped, 'a\\u0001b\\"c\\\\d')
  eq(invalid, false)
  local bad, bad_invalid = util.json_escape("\255")
  eq(bad, "\239\191\189")
  eq(bad_invalid, true)
  eq(util.is_valid_utf8("valid \194\162"), true)
  eq(util.is_valid_utf8("\255"), false)
end)

T.test("U03 util display escaping", function()
  eq(util.to_display("plain"), "plain")
  eq(util.to_display("a\\b"), "a\\\\b")
  eq(util.to_display("a\nb"), "a\\x0ab")
  eq(util.to_display("\194\130"), "\\u0082")
  eq(util.to_display("\226\128\170"), "\\u202a")
  eq(util.to_display("\255"), "\\xff")
end)

T.test("U04 module-name grammar boundaries", function()
  eq(resolver.validate_name("a"), true)
  eq(resolver.validate_name("a.b-c_d9"), true)
  assert(not resolver.validate_name(""))
  assert(not resolver.validate_name(".a"))
  assert(not resolver.validate_name("a."))
  assert(not resolver.validate_name("a..b"))
  assert(not resolver.validate_name("a/b"))
  assert(not resolver.validate_name("a b"))
  assert(not resolver.validate_name("a\\b"))
  assert(not resolver.validate_name(string.rep("a", 256)))
  eq(resolver.validate_name(string.rep("a", 255)), true)
  local _, err = resolver.validate_name("ab/cd")
  eq(err.offset, 3)
end)

T.test("U05 template splitting versions", function()
  local path = ";a;;b;"
  local t53 = resolver.split_templates("Lua 5.3", path, ";")
  eq(#t53, 2); eq(t53[1], "a"); eq(t53[2], "b")
  local t54 = resolver.split_templates("Lua 5.4", path, ";")
  eq(#t54, 5); eq(t54[1], ""); eq(t54[2], "a"); eq(t54[3], "")
  eq(t54[4], "b"); eq(t54[5], "")
  local t_empty54 = resolver.split_templates("Lua 5.4", "", ";")
  eq(#t_empty54, 1); eq(t_empty54[1], "")
  local t_empty55 = resolver.split_templates("Lua 5.5", "", ";")
  eq(#t_empty55, 1); eq(t_empty55[1], "")
  eq(#resolver.split_templates("Lua 5.3", "", ";"), 0)
end)

T.test("U06 substitution and entry points", function()
  eq(resolver.substitute("./?.lua", "?", "a/b"), "./a/b.lua")
  eq(resolver.substitute("no_marker", "?", "a"), "no_marker")
  eq(resolver.substitute("?/?", "?", "a"), "a/a")
  eq(resolver.to_path("a.b", "/"), "a/b")
  local primary, fallback = resolver.entry_points("foo.bar-baz", "-")
  eq(primary, "luaopen_foo_bar")
  eq(fallback, "luaopen_baz")
  local plain, no_fallback = resolver.entry_points("foo.bar", "-")
  eq(plain, "luaopen_foo_bar")
  eq(no_fallback, nil)
end)

T.test("U07 loaded/preload resolution", function()
  local ctx = {
    name = "math", version = "Lua 5.4", path = "", cpath = "",
    config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
    loaded = { math = {} }, preload = {}, searchers_ok = true,
  }
  local resolution = resolver.resolve(ctx, fake.new({}))
  eq(resolution.selected_kind, "loaded")
  eq(resolution.selected.stage, "loaded")
  ctx.loaded.math = false
  ctx.preload.math = function() error("must not run") end
  resolution = resolver.resolve(ctx, fake.new({}))
  eq(resolution.selected_kind, "preload")
  eq(resolution.loaded_false, true)
  ctx.preload.math = "not a function"
  resolution = resolver.resolve(ctx, fake.new({}))
  eq(resolution.preload_non_function, true)
  eq(resolution.no_match, true)
end)

T.test("U08 ELF identification and malformed headers", function()
  local id = elf.identify(header(2, 1, 1, 3, 62))
  eq(id.kind, "ok"); eq(id.e_type, 3); eq(id.e_machine, 62)
  eq(elf.identify("not elf").kind, "not_elf")
  eq(elf.identify("\127ELF\1\2").kind, "malformed")
  eq(elf.identify(header(3, 1, 1, 3, 62)).kind, "malformed")
  eq(elf.identify(header(2, 3, 1, 3, 62)).kind, "malformed")
  eq(elf.identify(header(2, 1, 2, 3, 62)).kind, "malformed")
  local other = elf.identify(header(1, 2, 1, 2, 3))
  local comparison = elf.compare_identity(other, id)
  eq(comparison.matches, false)
  eq(#comparison.differences, 3)
end)

T.test("U09 readelf row parsing", function()
  local output = table.concat({
    "Symbol table '.dynsym' contains 4 entries:",
    "   Num:    Value          Size Type    Bind   Vis      Ndx Name",
    "     0: 0000000000000000     0 NOTYPE  LOCAL  DEFAULT  UND ",
    "     1: 0000000000000000     0 NOTYPE  GLOBAL DEFAULT  UND lua_newuserdata",
    "     2: 0000000000001000    10 FUNC    GLOBAL DEFAULT   10 luaopen_lpeg",
    "     3: 0000000000002000    10 FUNC    WEAK   HIDDEN     11 luaopen_hidden",
    "",
  }, "\n")
  local parsed = elf.parse_dynsyms({ ok = true, status = 0, output = output },
    { lua_newuserdata = true, luaopen_lpeg = true, luaopen_hidden = true })
  eq(parsed.ok, true)
  eq(parsed.parsed, 4)
  eq(#parsed.rows, 3)
  eq(parsed.rows[1].name, "lua_newuserdata")
  eq(elf.classify_symbol(parsed.rows[1]), "undefined")
  eq(elf.classify_symbol(parsed.rows[2]), "ok_entry")
  eq(elf.classify_symbol(parsed.rows[3]), "unusual_entry")
  eq(elf.find_entry(parsed.rows, "luaopen_lpeg").status, "ok")
  eq(elf.parse_dynsyms({ ok = true, status = 0, output = "" }, {}).ok, false)
  eq(elf.parse_dynsyms({ ok = false, status = 1, output = "err" }, {}).ok, false)
  eq(elf.parse_dynsyms({ ok = true, status = 0, output = "readelf: Warning: x" }, {}).ok,
    false)
end)

T.test("U10 platform parsers", function()
  local kind, size = platform._parse_stat_output("81ed 42\n")
  eq(kind, "regular"); eq(size, 42)
  eq(platform._parse_stat_output("11b6 0\n"), "fifo")
  eq(platform._parse_stat_output("c1b6 0\n"), "socket")
  eq(platform._parse_stat_output("nonsense"), nil)
  eq(platform._open_error_kind("x: Permission denied"), "permission")
  eq(platform._open_error_kind("x: No such file or directory"), "absent")
  eq(platform._open_error_kind("x: Not a directory"), "absent")
  eq(platform._open_error_kind("x: Input/output error"), "other")
  local ok, code = platform._normalize_status(true, "exit", 0)
  eq(ok, true); eq(code, 0)
  ok, code = platform._normalize_status(nil, "exit", 2)
  eq(ok, false); eq(code, 2)
end)

T.test("U11 outcome precedence", function()
  eq(rules.outcome_of({ selection = "established", proven_failure = true }), "blocked")
  eq(rules.outcome_of({ selection = "established", proven_failure = true,
    has_relevant_limit = true }), "uncertain")
  eq(rules.outcome_of({ selection = "established", no_match = true }), "blocked")
  eq(rules.outcome_of({ selection = "provisional" }), "uncertain")
  eq(rules.outcome_of({ selection = "established", unknown_symbols = true }), "uncertain")
  eq(rules.outcome_of({ selection = "established" }), "located")
  eq(rules.outcome_of({ no_match = true }), "blocked")
end)

T.test("U12 renderer schema and empty arrays", function()
  local report = {
    schema_version = 1, module = "x",
    runtime = { executable = "/lua", version = "Lua 5.4", model = "fresh-stock",
      init_suppressed = {} },
    outcome = "blocked", selected = nil, candidates = {}, findings = {}, limits = {},
  }
  local json = render.json(report)
  assert(json:find('"schema_version": 1', 1, true))
  assert(json:find('"selected": null', 1, true))
  assert(json:find('"candidates": []', 1, true))
  assert(json:find('"findings": []', 1, true))
  assert(json:find('"limits": []', 1, true))
  local text = render.text(report)
  assert(text:find("Next step:", 1, true))
end)

T.test("U13 CLI argument parsing", function()
  local parsed = require("main").parse_args({
    "--lua", "/opt/lua", "--format", "json", "a.b",
  })
  eq(parsed.action, "diagnose"); eq(parsed.lua, "/opt/lua")
  eq(parsed.format, "json"); eq(parsed.module, "a.b")
  parsed = require("main").parse_args({
    "--format=text", "--lua=/opt/lua", "--", "-odd.name",
  })
  eq(parsed.module, "-odd.name")
  assert(not pcall(require("main").parse_args, { "--lua", "/x" }))
  assert(not pcall(require("main").parse_args, { "--lua", "/x", "a", "b" }))
  assert(not pcall(require("main").parse_args, { "--lua", "/x", "--bogus" }))
end)

T.test("U14 finding codes and canonical order", function()
  eq(rules.CODE_ORDER.ALREADY_LOADED, 1)
  eq(rules.CODE_ORDER.INSPECTION_LIMIT, 11)
  eq(rules.ABI_RULES[1].import, "lua_newuserdata")
  eq(rules.ABI_RULES[2].import, "lua_newuserdatauv")
  eq(#rules.ABI_RULES, 2)
end)

local failures = 0
for _, test in ipairs(tests) do
  local ok, err = pcall(test.fn)
  if ok then
    print("PASS " .. test.name)
  else
    failures = failures + 1
    io.stderr:write("FAIL " .. test.name .. ": " .. tostring(err) .. "\n")
  end
end
print(string.format("UNIT TOTAL=%d FAILURES=%d", #tests, failures))
os.exit(failures == 0 and 0 or 1)
