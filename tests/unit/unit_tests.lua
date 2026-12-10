-- Fixed-example unit tests for Require Lens. Run via run-unit.lua.

local util = require("util")
local platform = require("platform")
local resolver = require("resolver")
local elf = require("elf")
local bytecode = require("bytecode")
local source = require("source")
local source_deps = require("source_deps")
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
  local function u16(value)
    local low, high = value % 256, math.floor(value / 256)
    if enc == 1 then return string.char(low, high) end
    return string.char(high, low)
  end
  return "\127ELF" .. string.char(class, enc, ident_version, 0) .. string.rep("\0", 8)
    .. u16(e_type) .. u16(machine)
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
  eq(#resolver.split_templates("Lua 5.1", ";a;;b;", ";"), 2)
  eq(#resolver.split_templates("Lua 5.2", ";a;;b;", ";"), 2)
  eq(#resolver.split_templates("Lua 5.1", "", ";"), 0)
  eq(#resolver.split_templates("Lua 5.2", "", ";"), 0)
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
  local old_primary, old_fallback = resolver.entry_points("foo.bar-baz", "-",
    require("runtime").for_version("Lua 5.1"))
  eq(old_primary, "luaopen_baz")
  eq(old_fallback, nil)
end)

T.test("U15 runtime capability profiles", function()
  local runtime = require("runtime")
  local lua51 = assert(runtime.for_version("Lua 5.1"))
  eq(lua51.searchers_field, "loaders")
  eq(lua51.has_package_searchpath, false)
  eq(lua51.searcher_result_count, 1)
  eq(lua51.require_result_count, 1)
  eq(lua51.preserve_empty_path_templates, false)
  local lua52 = assert(runtime.for_version("Lua 5.2"))
  eq(lua52.searchers_field, "searchers")
  eq(lua52.versioned_path_environment, true)
  eq(lua52.has_package_searchpath, true)
  local lua54 = assert(runtime.detect("Lua 5.4", nil, { maxinteger = 2147483647 }))
  eq(lua54.integer_representation, "int32")
  eq(lua54.require_result_count, 2)
  local luajit = assert(runtime.detect("Lua 5.1", { version = "LuaJIT 2.1.0-beta3" }))
  eq(luajit.family, "LuaJIT")
  eq(luajit.searchers_field, "loaders")
  eq(luajit.cycle_guard, "sentinel")
  local unsupported = runtime.detect("Lua 5.1", { version = "LuaJIT 2.0.5" })
  eq(unsupported, nil)
  unsupported = runtime.detect("Lua 5.4", {})
  eq(unsupported, nil)
end)

T.test("U16 raw package-state reads do not invoke metamethods", function()
  local loaded_reads, preload_reads = 0, 0
  local ctx = {
    name = "math", version = "Lua 5.4", path = "", cpath = "",
    config = { dirsep = "/", sep = ";", mark = "?", igmark = "-" },
    loaded = setmetatable({}, { __index = function() loaded_reads = loaded_reads + 1 end }),
    preload = setmetatable({}, { __index = function() preload_reads = preload_reads + 1 end }),
    searchers_ok = true,
  }
  local resolution = resolver.resolve(ctx, fake.new({}))
  eq(resolution.selected_kind, nil)
  eq(loaded_reads, 0)
  eq(preload_reads, 0)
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

T.test("U29 bounded ELF dynamic metadata parsing", function()
  local output = table.concat({
    "Dynamic section at offset 0x2e00 contains 4 entries:",
    "  Tag        Type                         Name/Value",
    " 0x0000000000000001 (NEEDED)             Shared library: [liblensdep.so.1]",
    " 0x000000000000000e (SONAME)             Library soname: [libsample.so]",
    " 0x000000000000001d (RUNPATH)            Library runpath: [$ORIGIN/deps:/opt/private]",
    " 0x000000006ffffffb (FLAGS_1)            Flags: NOW NODEFLIB PIE",
  }, "\n")
  local parsed = elf.parse_dynamic({ ok = true, status = 0, output = output })
  eq(parsed.ok, true)
  eq(parsed.has_dynamic, true)
  eq(parsed.needed[1], "liblensdep.so.1")
  eq(parsed.soname, "libsample.so")
  eq(parsed.runpath[1], "$ORIGIN/deps:/opt/private")
  eq(parsed.nodeflib, true)
  eq(#parsed.rpath, 0)
  local note = rules.dynamic_metadata_note(parsed)
  assert(note:find("DT_NEEDED", 1, true))
  assert(note:find("liblensdep.so.1", 1, true))
  assert(note:find("DT_RUNPATH", 1, true))
  assert(note:find("full loader resolution is not established", 1, true))

  local bracket_name = elf.parse_dynamic({ ok = true, status = 0,
    output = "Dynamic section at offset 0x0 contains 1 entries:\n"
      .. " 0x0000000000000001 (NEEDED) Shared library: [lib]lens.so]\n" })
  eq(bracket_name.ok, true)
  eq(bracket_name.needed[1], "lib]lens.so")

  local no_dynamic = elf.parse_dynamic({ ok = true, status = 0,
    output = "There is no dynamic section in this file.\n" })
  eq(no_dynamic.ok, true)
  eq(no_dynamic.has_dynamic, false)
  assert(rules.dynamic_metadata_note(no_dynamic):find("no ELF dynamic section", 1, true))
  eq(elf.parse_dynamic({ ok = true, status = 0,
    output = "Dynamic section at offset 0x0 contains 0 entries:\n" }).has_dynamic, true)
  eq(elf.parse_dynamic({ ok = true, status = 0, output = "not readelf output\n" }).ok, false)
  eq(elf.parse_dynamic({ ok = true, status = 0,
    output = "Dynamic section at offset 0x0 contains 1 entries:\n" }).ok, false)
  eq(elf.parse_dynamic({ ok = true, status = 0,
    output = " 0x0000000000000001 (NEEDED) Shared library: [libx.so]\n" }).ok, false)
  eq(elf.parse_dynamic({ ok = true, status = 0,
    output = "readelf: Warning: malformed dynamic table\n" }).ok, false)
  eq(elf.parse_dynamic({ ok = true, status = 0, output = "", truncated = true }).ok, false)
  eq(elf.parse_dynamic({ ok = false, status = 2, output = "readelf: Error: bad file\n" }).ok,
    false)

  local many = { "Dynamic section at offset 0x0 contains 65 entries:" }
  for index = 1, 65 do
    many[#many + 1] = string.format(
      " 0x%016x (NEEDED)             Shared library: [lib%02d.so]", index, index)
  end
  local over_limit = elf.parse_dynamic({ ok = true, status = 0,
    output = table.concat(many, "\n") })
  eq(over_limit.ok, false)
  assert(over_limit.reason:find("count or byte limit", 1, true))

  local indexed = false
  local passive = setmetatable({ ok = true, status = 0,
    output = "There is no dynamic section in this file.\n" }, {
      __index = function() indexed = true; error("unexpected metamethod") end,
    })
  eq(elf.parse_dynamic(passive).ok, true)
  eq(indexed, false)
  local oversized_error = elf.parse_dynamic({ ok = false, status = 1,
    output = string.rep("E", 10000) })
  eq(oversized_error.ok, false)
  assert(#oversized_error.reason < 600)
end)

T.test("U59 embedded ELF dependency candidates preserve uncertainty", function()
  local analysis = elf.embedded_dependency_candidates({
    ok = true,
    needed = { "libone.so", "/opt/private/libdirect.so", "libplatform.so" },
    rpath = { "/old/path" },
    runpath = { "$ORIGIN/private:/usr/lib:$PLATFORM/lib:relative" },
  }, "/opt/app/modules/demo.so")
  eq(analysis.ok, true)
  eq(analysis.search_tag, "DT_RUNPATH")
  eq(#analysis.dependencies, 3)
  eq(analysis.dependencies[1].candidate_paths[1], "/opt/app/modules/private/libone.so")
  eq(analysis.dependencies[1].candidate_paths[2], "/usr/lib/libone.so")
  eq(analysis.dependencies[2].candidate_paths[1], "/opt/private/libdirect.so")
  eq(analysis.dependencies[3].candidate_paths[1], "/opt/app/modules/private/libplatform.so")
  assert(#analysis.limitations >= 2)

  local relative = elf.embedded_dependency_candidates({
    ok = true, needed = { "libcwd.so" }, rpath = { "" }, runpath = {},
  }, "relative/module.so")
  eq(relative.search_tag, "DT_RPATH")
  eq(#relative.dependencies[1].candidate_paths, 0)
  assert(relative.dependencies[1].reason:find("no absolute embedded", 1, true))
  assert(#relative.limitations > 0)

  local empty_tag = elf.embedded_dependency_candidates({
    ok = true, needed = { "libfallback.so" },
    rpath = { "/old/path" }, runpath = { "" },
  }, "/opt/app/module.so")
  eq(empty_tag.search_tag, "DT_RUNPATH")
  eq(#empty_tag.dependencies[1].candidate_paths, 0)
  assert(empty_tag.limitations[1]:find("empty embedded path tag", 1, true))

  local empty_component = elf.embedded_dependency_candidates({
    ok = true, needed = { "libone.so" }, rpath = { "/first::/last" }, runpath = {},
  }, "/opt/app/module.so")
  eq(empty_component.dependencies[1].candidate_paths[1], "/first/libone.so")
  eq(empty_component.dependencies[1].candidate_paths[2], "/last/libone.so")
  assert(empty_component.limitations[1]:find("process working directory", 1, true))

  local semicolon = elf.embedded_dependency_candidates({
    ok = true, needed = { "libone.so" }, rpath = {}, runpath = { "/first;/last" },
  }, "/opt/app/module.so")
  eq(semicolon.dependencies[1].candidate_paths[1], "/first;/last/libone.so")

  local repeated_tags = elf.embedded_dependency_candidates({
    ok = true, needed = { "libambiguous.so" },
    rpath = { "/old" }, runpath = { "/first", "/second" },
  }, "/opt/app/module.so")
  eq(repeated_tags.search_tag, "DT_RUNPATH")
  eq(#repeated_tags.dependencies[1].candidate_paths, 0)
  assert(repeated_tags.limitations[1]:find("multiple DT_RUNPATH tags", 1, true))

  local empty_path = elf.parse_dynamic({ ok = true, status = 0, output = table.concat({
    "Dynamic section at offset 0x0 contains 1 entries:",
    " 0x000000000000000f (RPATH) Library rpath: []",
  }, "\n") })
  eq(empty_path.ok, true)
  eq(#empty_path.rpath, 1)
  eq(empty_path.rpath[1], "")

  local many = {}
  for index = 1, 20 do many[index] = "lib" .. index .. ".so" end
  local capped = elf.embedded_dependency_candidates({
    ok = true, needed = many, rpath = { "/lib" }, runpath = {},
  }, "/app/module.so")
  eq(capped.truncated, true)
  eq(#capped.dependencies, 16)

  local object_path = "/tmp/" .. string.rep("a", 311) .. "é/module.so"
  local note = rules.embedded_dependency_note({
    ok = true, needed = { "liblong.so" }, rpath = { "$ORIGIN" }, runpath = {},
  }, object_path, { classify = function() return { kind = "missing" } end })
  assert(note:find("...", 1, true), "long candidate path was not bounded")
  eq(util.to_display(note), note, "candidate truncation split UTF-8")
end)

T.test("U10 platform parsers", function()
  local kind, size = platform._parse_stat_output("81ed|42|id\n")
  eq(kind, "regular"); eq(size, 42)
  local identity
  kind, size, identity = platform._parse_stat_output(
    "81ed|42|1:2:2026-12-09 10:11:12.123456789 +0000:2026-12-09 10:11:12.123456789 +0000\n")
  eq(kind, "regular"); eq(size, 42)
  assert(identity:find("1:2:", 1, true))
  eq(platform._parse_stat_output("11b6|0|id\n"), "fifo")
  eq(platform._parse_stat_output("c1b6|0|id\n"), "socket")
  eq(platform._parse_stat_output("nonsense"), nil)
  eq(platform._stat_error_kind("stat: cannot statx '/x': No such file or directory\n"),
    "absent")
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

T.test("U28 report redaction removes paths, secrets, and invalid path bytes", function()
  local report = {
    schema_version = 1, module = "sample", outcome = "uncertain",
    runtime = { executable = "/opt/private sdk/bin/lua", version = "Lua 5.4",
      model = "fresh-stock", init_suppressed = {} },
    selected = { stage = "lua", path = "/home/alice/work/acme-private/src/sample.lua" },
    candidates = {
      { stage = "lua", path = "/home/alice/work/acme-private/src/sample.lua", state = "selected" },
      { stage = "c", path = "/private/rock tree/sample.so", state = "uninspected" },
      { stage = "c", path = "/tmp/bad-\255/module.so", state = "uninspected" },
      { stage = "c", path = "/opt/private sdk/bin/sample.so", state = "uninspected" },
    },
    findings = {{ code = "INSPECTION_LIMIT", confidence = "likely",
      evidence = "Could not inspect /home/alice/work/acme-private/src/sample.lua; "
        .. "TOKEN=build-secret and \"api_key\":\"api-secret\"; "
        .. "cache at /private/rock tree/cache/index; "
        .. "loader paths $ORIGIN/deps:/home/lens-private-unique/private-libs;",
      action = "Review /opt/private sdk/bin/sample.so and Authorization: Bearer abc123." }},
    limits = { "Private cache: /private/rock tree/cache/index" },
  }
  local before = report.findings[1].evidence
  local clean = assert(render.redact(report, {
    home = "/home/alice", cwd = "/home/alice/work/acme-private",
    interpreter = "/opt/private sdk/bin/lua",
  }))
  eq(report.findings[1].evidence, before, "source report remains unchanged")
  eq(clean.redacted, true)
  local json = render.json(clean)
  assert(json:find('"redacted": true', 1, true))
  assert(json:find("<project-path-1>", 1, true))
  assert(json:find("<home>", 1, true) == nil)
  assert(json:find("<interpreter>", 1, true))
  assert(json:find("<interpreter-path-1>", 1, true))
  assert(json:find("<path-", 1, true))
  assert(not json:find("/home/alice", 1, true))
  assert(not json:find("acme-private", 1, true))
  assert(not json:find("private sdk", 1, true))
  assert(not json:find("rock tree", 1, true))
  assert(not json:find("/home/lens-private-unique/private-libs", 1, true))
  assert(not json:find("build-secret", 1, true))
  assert(not json:find("api-secret", 1, true))
  assert(not json:find("abc123", 1, true))
  assert(not json:find("bad-", 1, true))
  assert(not json:find("path_hex", 1, true))
  local repeat_clean = assert(render.redact(report, {
    home = "/home/alice", cwd = "/home/alice/work/acme-private",
    interpreter = "/opt/private sdk/bin/lua",
  }))
  eq(render.json(repeat_clean), json, "redaction placeholders are deterministic")
  local text = render.text(clean)
  assert(text:find("Privacy: redacted paths", 1, true))
  assert(not text:find("/private/", 1, true))
  assert(not text:find("build-secret", 1, true))
  assert(not text:find("api-secret", 1, true))
  assert(not text:find("abc123", 1, true))
end)

T.test("U29 report redaction handles Windows path case and separators", function()
  local report = {
    schema_version = 1, module = "sample", outcome = "located",
    runtime = { executable = "C:\\Program Files\\Lua\\lua.exe", version = "Lua 5.4",
      model = "fresh-stock", init_suppressed = {} },
    selected = { stage = "lua", path = "C:\\Users\\Alice\\Project\\main.lua" },
    candidates = {
      { stage = "lua", path = "C:\\Users\\Alice\\Project\\main.lua", state = "selected" },
      { stage = "c", path = "\\\\fileserver\\private share\\lpeg.dll", state = "uninspected" },
    },
    findings = {{ code = "LUA_FILE", confidence = "observed",
      evidence = "Loaded from c:/users/alice/project/main.lua; "
        .. "also checked \\\\fileserver\\private share\\lpeg.dll.",
      action = "Use the configured module path." }},
    limits = {},
  }
  local clean = assert(render.redact(report, {
    home = "C:\\Users\\Alice", userprofile = "C:\\Users\\Alice",
    cwd = "c:\\users\\alice\\Project",
    interpreter = "C:\\Program Files\\Lua\\lua.exe",
  }))
  local json = render.json(clean)
  assert(json:find("<project-path-", 1, true))
  assert(json:find("<interpreter>", 1, true))
  assert(not json:find("Alice", 1, true))
  assert(not json:find("Project", 1, true))
  assert(not json:find("Program Files", 1, true))
  assert(not json:find("fileserver", 1, true))
  assert(not json:find("private share", 1, true))
end)

T.test("U30 report redaction rejects over-budget input without partial output", function()
  local report = {
    schema_version = 1, module = "sample", outcome = "located",
    runtime = { executable = "/lua", version = "Lua 5.4", model = "fresh-stock",
      init_suppressed = {} },
    selected = nil, candidates = {}, findings = {}, limits = { string.rep("x", 65537) },
  }
  local clean, err = render.redact(report, {})
  eq(clean, nil)
  assert(err:find("redaction input budget", 1, true))
  eq(report.limits[1], string.rep("x", 65537), "source report is untouched")

  report.limits = {}
  for index = 1, 2050 do
    report.candidates[index] = { stage = "lua", path = "/private/tree/module-" .. index .. ".lua",
      state = "missing" }
  end
  clean, err = render.redact(report, {})
  eq(clean, nil)
  assert(err:find("redaction input budget", 1, true))
  eq(#report.candidates, 2050, "oversized candidate list remains intact")
  eq(render.redact(report, "not a context"), nil)
end)

T.test("U13 CLI argument parsing", function()
  local parsed = require("main").parse_args({
    "--lua", "/opt/lua", "--format", "json", "--redact",
    "--source-dependencies", "a.b",
  })
  eq(parsed.action, "diagnose"); eq(parsed.lua, "/opt/lua")
  eq(parsed.format, "json"); eq(parsed.module, "a.b"); eq(parsed.redact, true)
  eq(parsed.source_dependencies, true)
  parsed = require("main").parse_args({
    "--lua", "/opt/lua", "--dependency-graph", "a.b",
  })
  eq(parsed.dependency_graph, true)
  eq(parsed.source_dependencies, true)
  parsed = require("main").parse_args({
    "--dependency-graph-depth", "2", "--lua=/opt/lua", "a.b",
  })
  eq(parsed.dependency_graph, true)
  eq(parsed.source_dependencies, true)
  eq(parsed.dependency_graph_depth, 2)
  eq(parsed.recursive_dependency_graph, true)
  parsed = require("main").parse_args({
    "--format=text", "--lua=/opt/lua", "--", "-odd.name",
  })
  eq(parsed.module, "-odd.name")
  assert(not pcall(require("main").parse_args, { "--lua", "/x" }))
  assert(not pcall(require("main").parse_args, { "--lua", "/x", "a", "b" }))
  assert(not pcall(require("main").parse_args, { "--lua", "/x", "--bogus" }))
  assert(not pcall(require("main").parse_args,
    { "--lua", "/x", "--redact", "--redact", "a" }))
  assert(not pcall(require("main").parse_args,
    { "--lua", "/x", "--source-dependencies", "--source-dependencies", "a" }))
  assert(not pcall(require("main").parse_args,
    { "--lua", "/x", "--dependency-graph", "--dependency-graph", "a" }))
  for _, depth in ipairs({ "0", "4", "02", "2.0", "" }) do
    assert(not pcall(require("main").parse_args,
      { "--lua", "/x", "--dependency-graph-depth", depth, "a" }))
  end
  assert(not pcall(require("main").parse_args,
    { "--lua", "/x", "--dependency-graph-depth", "1",
      "--dependency-graph-depth", "2", "a" }))
end)

T.test("U14 finding codes and canonical order", function()
  eq(rules.CODE_ORDER.ALREADY_LOADED, 1)
  eq(rules.CODE_ORDER.INSPECTION_LIMIT, 11)
  eq(rules.ABI_RULES[1].import, "lua_newuserdata")
  eq(rules.ABI_RULES[2].import, "lua_newuserdatauv")
  eq(#rules.ABI_RULES, 2)
  assert(rules.ABI_RULES[2].versions["Lua 5.1"])
  assert(rules.ABI_RULES[2].versions["Lua 5.2"])
  assert(rules.ABI_RULES[2].versions["Lua 5.3"])
  eq(#rules.ABI_API_RULES, 14)
  local api_rules = {}
  for _, rule in ipairs(rules.ABI_API_RULES) do api_rules[rule.import] = rule end
  assert(api_rules.lua_getfenv.versions["Lua 5.2"])
  assert(api_rules.lua_getfenv.versions["Lua 5.5"])
  assert(api_rules.lua_getfenv.versions["Lua 5.1"] == nil)
  assert(api_rules.lua_getuservalue.versions["Lua 5.4"])
  assert(api_rules.lua_getuservalue.versions["Lua 5.3"] == nil)
  assert(api_rules.lua_getuservalue.versions["Lua 5.1"])
  assert(api_rules.lua_resetthread.versions["Lua 5.5"])
  assert(api_rules.lua_resetthread.versions["Lua 5.4"] == nil)
  assert(api_rules.lua_resetthread.versions["Lua 5.1"])
end)

T.test("U58 portable symbol evidence stays a PUC-only hypothesis", function()
  local path = "/tmp/libfixture.so"
  local resolution = {
    selected_kind = "selected",
    selected = { stage = "c", path = path },
    winner = { stage = "c", path = path, template_index = 1,
      class = { kind = "regular", size = 128 } },
    candidates = { { stage = "c", path = path, state = "selected" } },
    limits = {}, relevant_limits = {}, entry_point = "luaopen_fixture",
  }
  local ctx = { name = "fixture", version = "Lua 5.3", executable = "/lua",
    path = "", cpath = "", config = { dirsep = "/", sep = ";", mark = "?",
      igmark = "-" }, loaded = {}, preload = {} }
  local function adapter()
    local value = fake.new()
    function value:native_identity()
      return "symbols", "fixture|luaopen_fixture|lua_getfenv"
    end
    return value
  end
  local report = rules.diagnose(ctx, resolution, adapter(), {
    family = "PUC Lua", version = "Lua 5.3",
  })
  eq(report.outcome, "uncertain")
  eq(report.selected.path, path)
  local evidence
  for _, item in ipairs(report.findings) do
    if item.code == "ABI_IMPORT_HINT" then evidence = item.evidence end
  end
  assert(evidence and evidence:find("lua_getfenv", 1, true))
  assert(evidence:find("dependency or custom runtime may provide", 1, true))
  local jit_ctx = {}
  for key, value in pairs(ctx) do jit_ctx[key] = value end
  jit_ctx.version = "Lua 5.1"
  local jit_report = rules.diagnose(jit_ctx, resolution, adapter(), {
    family = "LuaJIT", version = "Lua 5.3",
  })
  eq(jit_report.outcome, "located")
  for _, item in ipairs(jit_report.findings) do
    assert(item.code ~= "ABI_IMPORT_HINT")
  end
end)

T.test("U22 native inspection commands are time bounded", function()
  local adapter = platform.new({ timeout_path = "/usr/bin/timeout", timeout_seconds = 1 })
  local result = adapter:_run(
    "LC_ALL=C /bin/sh -c 'trap \"\" TERM; exec /bin/sleep 5'", 65536)
  assert(result.timed_out or result.status == 137)
  eq(result.ok, false)
  result = adapter:_run("LC_ALL=C printf 'ok'", 65536)
  eq(result.output, "ok")
  eq(result.timed_out, nil)
end)

T.test("a killed inspection is not a confirmed timeout", function()
  local status = 124
  local adapter = platform.new({
    timeout_path = "/usr/bin/timeout",
    popen = function()
      return {
        read = function() return "\0" .. tostring(status) end,
        close = function() return true, "exit", 0 end,
      }
    end,
  })
  eq(adapter:_run("stat", 64).timed_out, true)
  status = 137
  local killed = adapter:_run("stat", 64)
  eq(killed.ok, false)
  eq(killed.status, 137)
  eq(killed.timed_out, nil)
  adapter.probed, adapter.stat_path = true, "/usr/bin/stat"
  local file = adapter:classify("fixture.lua")
  eq(file.kind, "uninspected")
  eq(file.blocks, true)
  assert(file.limit:find("137", 1, true))
  local symbols = adapter:readelf_dynsyms("fixture.so")
  assert(symbols.tool_error.message:find("137", 1, true))
end)

T.test("binary output and process status are independent", function()
  local adapter = platform.new({ timeout_path = "/usr/bin/timeout" })
  local result = adapter:_run("printf 'timeout: sending signal'", 23)
  eq(result.ok, true)
  eq(result.output, "timeout: sending signal")
  result = adapter:_run("printf '123456'", 5)
  eq(result.truncated, true)
  result = adapter:_run("printf '12345'", 5)
  eq(result.output, "12345")
  result = adapter:_run("printf 'x'; exit 7", 1)
  eq(result.status, 7)
  eq(result.ok, false)
end)

T.test("tool discovery is lazy and caches unavailable tools", function()
  local adapter = platform.new({ tool_dirs = { "/tools" } })
  local seen = {}
  function adapter:_probe_one(name)
    seen[name] = (seen[name] or 0) + 1
    if name == "readelf" or name == "head" then return nil end
    return "/tools/" .. name
  end
  assert(adapter:probe_tools())
  eq(seen.readelf, nil)
  eq(seen.head, nil)
  eq(adapter:readelf_dynamic("fixture").tool_error.tool, "readelf")
  eq(adapter:readelf_dynsyms("fixture").tool_error.tool, "readelf")
  eq(seen.readelf, 1)
  eq(adapter:read_prefix("fixture", 2), nil)
  eq(adapter:read_prefix("fixture", 3), nil)
  eq(seen.head, 1)
  eq(table.concat(platform.split_tool_path(".:/usr/bin::relative"), ":"), "/usr/bin")
  eq(#platform.split_tool_path(".:relative"), 0)
end)

T.test("executable identity compares both device and inode without numeric coercion", function()
  local adapter = platform.new()
  adapter.probed, adapter.stat_path = true, "/usr/bin/stat"
  function adapter:self_pid() return "123" end
  local output = "2 9007199254740993\n2 9007199254740993\n"
  function adapter:_run(command)
    assert(command:find("-- '/requested interpreter' /proc/123/exe", 1, true))
    return { ok = true, output = output }
  end
  eq(adapter:matches_executable("/requested interpreter"), true)
  output = "2 9007199254740993\n2 9007199254740992\n"
  eq(adapter:matches_executable("/requested interpreter"), false)
  output = "2 9007199254740993\n"
  eq(adapter:matches_executable("/requested interpreter"), nil)
end)

T.test("U25 candidate headers use bounded external reads", function()
  local header = "\127ELF" .. string.rep("x", 16)
  local command_seen, open_calls = nil, 0
  local adapter = platform.new({
    popen = function(command)
      command_seen = command
      return {
        read = function(_, limit) return (header .. "\000000"):sub(1, limit) end,
        close = function() return true, "exit", 0 end,
      }
    end,
    open = function()
      open_calls = open_calls + 1
      error("candidate must not be opened in this process")
    end,
  })
  adapter.probed = true
  adapter.head_path = "/usr/bin/head"
  eq(adapter:read_header("candidate.so"), header)
  assert(command_seen:find("head.*%-c 20", 1) ~= nil)
  eq(open_calls, 0)

  adapter.io_popen = function(command)
    return {
      read = function() return string.rep("x", 21) .. "\000000" end,
      close = function() return true, "exit", 0 end,
    }
  end
  local bytes, err = adapter:read_header("candidate.so")
  eq(bytes, nil)
  assert(err:find("more bytes than requested", 1, true) ~= nil)
end)

T.test("U30 PUC bytecode headers match only their own runtime profile", function()
  local function header(minor, int_size)
    int_size = int_size or 8
    local old_prefix = "\27Lua" .. string.char(0x50 + minor) .. "\0"
    if minor == 1 then return old_prefix .. string.rep("x", 6) end
    if minor == 2 then
      return old_prefix .. string.char(1, 4, 8, 4, 8, 0)
        .. "\25\147\13\10\26\10"
    end
    local prefix = old_prefix .. "\25\147\13\10\26\10"
    if minor == 3 then
      return prefix .. string.char(4, 8, 4, int_size, 8)
        .. string.rep("x", int_size + 8)
    end
    if minor == 4 then
      return prefix .. string.char(4, int_size, 8)
        .. string.rep("x", int_size + 8)
    end
    return prefix .. string.char(4) .. string.rep("x", 4)
      .. string.char(4) .. string.rep("x", 4)
      .. string.char(int_size) .. string.rep("x", int_size)
      .. string.char(8) .. string.rep("x", 8)
  end
  for minor = 1, 5 do
    local version = "Lua 5." .. minor
    local reference = header(minor)
    local size = #reference
    eq(bytecode.puc_header_size(reference, minor), size)
    local runtime = { family = "PUC Lua", minor = minor, version = version,
      bytecode_reference = reference }
    eq(bytecode.inspect(reference .. "body", size + 4, runtime).kind, "compatible")
    local different = reference:sub(1, size - 1) .. string.char(255)
    eq(bytecode.inspect(different, size, runtime).kind, "incompatible")
    eq(bytecode.inspect(reference:sub(1, size - 1), size - 1, runtime).kind,
      "incompatible")
    eq(bytecode.inspect(reference:sub(1, size - 1), size + 1, runtime).kind,
      "unavailable")
  end
  local int32_reference = header(4, 4)
  eq(#int32_reference, 27)
  eq(bytecode.puc_header_size(int32_reference, 4), 27)
  eq(bytecode.inspect(int32_reference .. "body", #int32_reference + 4,
    { family = "PUC Lua", minor = 4, version = "Lua 5.4",
      bytecode_reference = int32_reference }).kind, "compatible")
  eq(bytecode.inspect("return true", 11,
    { family = "PUC Lua", minor = 5, version = "Lua 5.5" }).kind, "source")
  local lua52 = header(2)
  local lua52_runtime = { family = "PUC Lua", minor = 2, version = "Lua 5.2",
    bytecode_reference = lua52 }
  eq(bytecode.inspect("\239\187\191" .. lua52 .. "body", #lua52 + 7, lua52_runtime).kind,
    "compatible")
  local lua51 = header(1)
  eq(bytecode.inspect("#!/usr/bin/lua\n" .. lua51 .. "body", #lua51 + 19,
    { family = "PUC Lua", minor = 1, version = "Lua 5.1",
      bytecode_reference = lua51 }).kind, "compatible")
  eq(bytecode.inspect("\239\187\191" .. lua51, #lua51 + 3,
    { family = "PUC Lua", minor = 1, version = "Lua 5.1",
      bytecode_reference = lua51 }).kind, "source")
  eq(bytecode.inspect("#!/usr/bin/lua\n" .. "\27LJ\2\10", 20,
    { family = "LuaJIT", bytecode_reference = "\27LJ\2\8", ffi_available = true }).kind,
    "incompatible")
  eq(bytecode.inspect("#" .. string.rep("x", 63), 100, lua52_runtime).kind,
    "unavailable")
end)

T.test("U31 LuaJIT bytecode checks version flags and bounded fields", function()
  local function chunk(flags, name)
    name = name or ""
    return "\27LJ\2" .. string.char(flags) .. string.char(#name) .. name .. "body"
  end
  local runtime = { family = "LuaJIT", version = "Lua 5.1",
    bytecode_reference = chunk(8, "reference"), ffi_available = true }
  eq(bytecode.inspect(chunk(8, "candidate"), #chunk(8, "candidate"), runtime).kind,
    "compatible")
  eq(bytecode.inspect(chunk(9, "candidate"), #chunk(9, "candidate"), runtime).kind,
    "compatible")
  eq(bytecode.inspect(chunk(0, "candidate"), #chunk(0, "candidate"), runtime).kind,
    "incompatible")
  eq(bytecode.inspect(chunk(32), #chunk(32), runtime).kind, "incompatible")
  eq(bytecode.inspect("\27LJ\3\8", 5, runtime).kind, "incompatible")
  eq(bytecode.inspect("\27LJ\2\128\128\128\128\128", 9, runtime).kind,
    "unavailable")
  eq(bytecode.inspect("\27LJ\2\128\128\128\128\16", 9, runtime).kind,
    "unavailable")
  eq(bytecode.inspect(chunk(12, "ffi"), #chunk(12, "ffi"),
    { family = "LuaJIT", bytecode_reference = chunk(8), ffi_available = false }).kind,
    "unavailable")
  eq(bytecode.inspect(chunk(12, "ffi"), #chunk(12, "ffi"),
    { family = "LuaJIT", bytecode_reference = chunk(8), ffi_available = nil }).kind,
    "unavailable")
end)

T.test("U32 bytecode findings keep selection and expose unreadable prefixes", function()
  local profile = assert(require("runtime").detect(
    _VERSION, rawget(_G, "jit"), math))
  local reference = string.dump(function() return true end)
  local first_change = profile.family == "LuaJIT" and 4 or 5
  local changed = string.char((reference:byte(first_change) + 1) % 256)
  local mismatch = reference:sub(1, first_change - 1) .. changed
    .. reference:sub(first_change + 1)
  local path = "/tmp/require-lens-bytecode-unit.lua"
  local ctx = { name = "sample", version = _VERSION, profile = profile,
    loaded = {}, preload = {}, searchers_ok = true }
  local function resolution()
    local candidate = { stage = "lua", path = path, state = "selected",
      class = { kind = "regular", size = #mismatch } }
    return { selected_kind = "selected", selected = { stage = "lua", path = path },
      winner = candidate, candidates = { candidate }, limits = {}, root_candidates = {} }
  end
  local function runtime_state()
    return { executable = "/lua", version = _VERSION, family = profile.family,
      implementation = profile.implementation, minor = profile.minor,
      integer_representation = profile.integer_representation,
      searchers_field = profile.searchers_field, bytecode_reference = reference,
      ffi_available = profile.family == "LuaJIT" and true or nil }
  end
  local report = rules.diagnose(ctx, resolution(), fake.new({ prefixes = {
    [path] = mismatch,
  } }), runtime_state())
  eq(report.outcome, "blocked")
  eq(report.selected.path, path)
  local evidence = report.findings[1].evidence
  assert(evidence:find("will reject", 1, true))

  report = rules.diagnose(ctx, resolution(), fake.new({ prefixes = {
    [path] = false,
  } }), runtime_state())
  eq(report.outcome, "uncertain")
  eq(report.selected.path, path)
  local has_limit = false
  for _, item in ipairs(report.findings) do
    if item.code == "INSPECTION_LIMIT" then has_limit = true end
  end
  eq(has_limit, true)
end)

T.test("U33 bytecode prefix reads stay within the fixed budget", function()
  local captured, opens = nil, 0
  local adapter = platform.new({ popen = function(command)
    captured = command
    return {
      read = function(_, limit) return (string.rep("x", 64) .. "\000000"):sub(1, limit) end,
      close = function() return true, "exit", 0 end,
    }
  end, open = function() opens = opens + 1; error("candidate opened in-process") end })
  adapter.probed = true
  adapter.head_path = "/usr/bin/head"
  eq(adapter:read_prefix("candidate.lua", bytecode.PREFIX_BYTES), string.rep("x", 64))
  assert(captured:find("head.*%-c 64", 1))
  eq(opens, 0)
  local value, err = adapter:read_prefix("candidate.lua", bytecode.PREFIX_BYTES + 1)
  eq(value, nil)
  assert(err:find("prefix length", 1, true))
end)

T.test("U38 source compile responses are bounded and normalized", function()
  eq(source.parse_output("OK\n").kind, "ok")
  local dependencies = source.parse_output("OK-DEPS 1,1,0|2:666f6f,8:6261722e62617a\n")
  eq(dependencies.kind, "ok")
  eq(dependencies.analysis.status, "partial")
  eq(dependencies.analysis.complete, false)
  eq(#dependencies.analysis.literal_requires, 2)
  eq(dependencies.analysis.literal_requires[1].module, "foo")
  eq(dependencies.analysis.literal_requires[1].line, 2)
  eq(dependencies.analysis.literal_requires[2].module, "bar.baz")
  eq(dependencies.analysis.dynamic_calls, 1)
  eq(dependencies.analysis.unsupported_literals, 1)
  eq(dependencies.analysis.truncated, false)
  eq(source.parse_output("OK-DEPS-ERROR\n").analysis.status, "unavailable")
  eq(source.parse_output("OK-DEPS invalid\n").kind, "unavailable")
  local syntax = source.parse_output("SYNTAX 23\n")
  eq(syntax.kind, "syntax_error")
  eq(syntax.line, 23)
  eq(source.parse_output("SYNTAX\n").line, nil)
  eq(source.parse_output("LIMIT\n").kind, "too_large")
  eq(source.parse_output("UNKNOWN file-changed\n").kind, "changed")
  eq(source.parse_output("other output\n").kind, "unavailable")
  eq(source.parse_output(string.rep("x", source.MAX_RESULT_BYTES + 1) .. "\n").kind, "unavailable")
end)

T.test("U39 source syntax findings preserve selection and never expose parser text", function()
  local profile = assert(require("runtime").detect(_VERSION, rawget(_G, "jit"), math))
  local path = "/tmp/require-lens-source-unit.lua"
  local text = "return true\n"
  local candidate = { stage = "lua", path = path, state = "selected",
    class = { kind = "regular", size = #text, identity = "fixture-identity" } }
  local resolution = { selected_kind = "selected", selected = { stage = "lua", path = path },
    winner = candidate, candidates = { candidate }, limits = {}, root_candidates = {} }
  local ctx = { name = "sample", version = _VERSION, profile = profile,
    loaded = {}, preload = {}, searchers_ok = true }
  local runtime = { executable = "/lua", version = _VERSION, family = profile.family,
    implementation = profile.implementation, minor = profile.minor,
    integer_representation = profile.integer_representation,
    searchers_field = profile.searchers_field,
    bytecode_reference = string.dump(function() return true end) }

  local adapter = fake.new({ prefixes = {
    [path] = text,
  }, compiled = { [path] = { kind = "syntax_error", line = 3, raw = "private token" } } })
  local report = rules.diagnose(ctx, resolution, adapter, runtime)
  eq(report.outcome, "blocked")
  eq(report.selected.path, path)
  assert(report.findings[1].evidence:find("line 3", 1, true))
  assert(not report.findings[1].evidence:find("private token", 1, true))
  local compile_call
  for _, call in ipairs(adapter.calls) do
    if call.method == "compile_source" then compile_call = call end
  end
  assert(compile_call)
  eq(compile_call.expected_identity, "fixture-identity")

  report = rules.diagnose(ctx, resolution, fake.new({ prefixes = { [path] = text },
    compiled = { [path] = { kind = "ok" } } }), runtime)
  eq(report.outcome, "located")
  assert(report.findings[1].evidence:find("compiler accepted", 1, true))

  local oversized = { stage = "lua", path = path, state = "selected",
    class = { kind = "regular", size = source.MAX_BYTES + 1,
      identity = "fixture-identity" } }
  local oversized_resolution = { selected_kind = "selected",
    selected = { stage = "lua", path = path }, winner = oversized,
    candidates = { oversized }, limits = {}, root_candidates = {} }
  report = rules.diagnose(ctx, oversized_resolution,
    fake.new({ prefixes = { [path] = text },
      compiled = { [path] = { kind = "too_large" } } }), runtime)
  eq(report.outcome, "uncertain")
  eq(report.selected.path, path)
end)

T.test("U40 source dependency scanner respects Lua lexical boundaries", function()
  local result = assert(source_deps.scan([===[
    -- require("commented")
    local text = "require('string')"
    local long = [==[ require("long string") ]==]
    local same = require -- comments may separate tokens
      ( "alpha.beta-1" )
    local sugar = require 'second'
    local bracket = require[[third.part]]
    object.require("field")
    object:require("method")
  ]===]))
  eq(#result.literal_requires, 3)
  eq(result.literal_requires[1].module, "alpha.beta-1")
  eq(result.literal_requires[2].module, "second")
  eq(result.literal_requires[3].module, "third.part")
  eq(result.literal_requires[1].line, 5)
  eq(result.dynamic_calls, 0)
  eq(result.unsupported_literals, 0)
  eq(result.truncated, false)
end)

T.test("U41 source dependency scanner marks dynamic and unsupported calls", function()
  local result = assert(source_deps.scan([===[
    require(name)
    require { name = "computed" }
    require("prefix" .. suffix)
    require("escaped\\x2ename")
    require("bad/name")
    local αrequire = function() end
    αrequire("not-a-global-call")
    object.require("field")
  ]===]))
  eq(#result.literal_requires, 0)
  eq(result.dynamic_calls, 3)
  eq(result.unsupported_literals, 2)
  eq(result.truncated, false)
end)

T.test("U42 source dependency scanner enforces source and result budgets", function()
  local too_large, size_err = source_deps.scan(string.rep(" ", source_deps.MAX_SOURCE_BYTES + 1))
  eq(too_large, nil)
  eq(size_err, "source exceeds the 1 MiB scan budget")

  local pieces = {}
  for index = 1, source_deps.MAX_LITERAL_CALLS + 2 do
    pieces[#pieces + 1] = "require('mod" .. index .. "')\n"
  end
  local result = assert(source_deps.scan(table.concat(pieces)))
  eq(#result.literal_requires, source_deps.MAX_LITERAL_CALLS)
  eq(result.truncated, true)
end)

T.test("U43 v2 redaction replaces module identities consistently", function()
  local report = {
    schema_version = 2, module = "private.root", outcome = "located",
    runtime = { executable = "/opt/lua/bin/lua", version = "Lua 5.4",
      model = "fresh-stock", init_suppressed = {} },
    selected = { stage = "lua", path = "/private/project/root.lua" },
    candidates = {{ stage = "lua", path = "/private/project/root.lua", state = "selected" }},
    findings = {}, limits = {},
    source_analysis = {
      status = "partial", method = "bounded-lexical-scan", complete = false,
      literal_requires = {
        { module = "private.dep", line = 1 },
        { module = "private.dep", line = 2 },
        { module = "private.root", line = 3 },
      },
      dynamic_calls = 0, unsupported_literals = 0, truncated = false,
    },
  }
  local clean = assert(render.redact(report, { home = "/home/user",
    cwd = "/private/project", interpreter = "/opt/lua/bin/lua" }))
  eq(clean.module, clean.source_analysis.literal_requires[3].module)
  eq(clean.source_analysis.literal_requires[1].module,
    clean.source_analysis.literal_requires[2].module)
  assert(clean.module ~= "private.root")
  assert(clean.source_analysis.literal_requires[1].module ~= "private.dep")
  local json = render.json(clean)
  assert(not json:find("private.root", 1, true))
  assert(not json:find("private.dep", 1, true))
  assert(json:find("__rl_redacted_module_", 1, true))
  eq(report.module, "private.root")
end)

T.test("U44 source dependency scanner counts CR, LF, and CRLF lines", function()
  local cr = assert(source_deps.scan(
    "local first = 1\rlocal a = require('cr.only')\r-- skip require('hidden')\r"
      .. "require('after.comment')\r"))
  eq(#cr.literal_requires, 2)
  eq(cr.literal_requires[1].line, 2)
  eq(cr.literal_requires[2].line, 4)

  local crlf = assert(source_deps.scan(
    "-- comment\r\nrequire('first')\r\nrequire 'second'\r\n"))
  eq(#crlf.literal_requires, 2)
  eq(crlf.literal_requires[1].line, 2)
  eq(crlf.literal_requires[2].line, 3)
end)

T.test("U46 source dependency scanner skips function declarations named require", function()
  local declarations = assert(source_deps.scan(
    "function require(name) end\nlocal function require(value) end\n"))
  eq(#declarations.literal_requires, 0)
  eq(declarations.dynamic_calls, 0)

  local actual_call = assert(source_deps.scan(
    "function require(name) end\nrequire(computed_name)\n"))
  eq(actual_call.dynamic_calls, 1)
end)

assert(loadfile(arg[1] .. "/tests/unit/runtime_differential.lua"))()(T, eq)
assert(loadfile(arg[1] .. "/tests/unit/native_graph_tests.lua"))()(T, eq)
assert(loadfile(arg[1] .. "/tests/unit/diagnostics_tests.lua"))()(T, eq)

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
