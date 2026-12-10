local repo, work, fennel_path = arg[1], arg[2], arg[3]
local verbose = arg[4] == "--verbose"
assert(type(repo) == "string" and type(work) == "string" and type(fennel_path) == "string")

package.path = fennel_path .. ";" .. package.path
local fennel = require("fennel")
package.path = ""
package.cpath = ""

local source_path = work .. "/source/?.fnl"
fennel.path = source_path

local diagnostics = dofile(repo .. "/src/diagnostics.lua")
local factory = dofile(repo .. "/examples/fennel/cache_searcher.lua")
local source_file = work .. "/source/demo/cacheable.fnl"
local macro_file = work .. "/source/demo/macros.fnl"

local function has_event(events, kind, searcher_index)
  for _, event in ipairs(events) do
    if event.kind == kind and (searcher_index == nil or event.searcher == searcher_index) then
      return event
    end
  end
  return nil
end

local function count_event(events, kind)
  local count = 0
  for _, event in ipairs(events) do
    if event.kind == kind then count = count + 1 end
  end
  return count
end

local function write_file(path, contents)
  local file = assert(io.open(path, "wb"))
  assert(file:write(contents))
  assert(file:close())
end

local function require_with_trace(name)
  assert(diagnostics.enable_load_trace({ include_messages = true }))
  local ok, value = pcall(require, name)
  local trace = diagnostics.disable_trace()
  return ok, value, trace
end

local searchers = package.searchers or package.loaders
assert(type(searchers) == "table")

-- Exercise Fennel's documented stock searcher before the reference cache.
local upstream = fennel.makeSearcher({ path = source_path })
searchers[#searchers + 1] = upstream
local stock_c_searcher = searchers[3]
local baseline_ok, baseline_value, baseline_trace = require_with_trace("demo.baseline")
assert(baseline_ok, baseline_value)
assert(baseline_value == "upstream-fennel")
local upstream_index = #searchers
assert(has_event(baseline_trace.events, "searcher-result", upstream_index))
assert(has_event(baseline_trace.events, "loader-start", upstream_index))
table.remove(searchers, upstream_index)
if verbose then
  io.write("  stock Fennel searcher: loaded demo.baseline\n")
end

-- A caller-provided runtime build ID is part of the cache fingerprint.
local context_a = factory.new({
  fennel = fennel,
  path = source_path,
  cache_dir = work .. "/cache",
  cache_context = "application-lua-build-a",
})
searchers[3] = context_a.searcher
rawset(package.loaded, "demo.baseline", nil)
local context_ok, context_value = pcall(require, "demo.baseline")
assert(context_ok and context_value == "upstream-fennel")
assert(has_event(context_a.events, "cache-write"))
local context_a_write = has_event(context_a.events, "cache-write")
local context_b = factory.new({
  fennel = fennel,
  path = source_path,
  cache_dir = work .. "/cache",
  cache_context = "application-lua-build-b",
})
searchers[3] = context_b.searcher
rawset(package.loaded, "demo.baseline", nil)
context_ok, context_value = pcall(require, "demo.baseline")
assert(context_ok and context_value == "upstream-fennel")
local context_b_miss = has_event(context_b.events, "cache-read-miss")
  or has_event(context_b.events, "cache-miss")
assert(context_b_miss and context_a_write.path ~= context_b_miss.path)
assert(has_event(context_b.events, "source-compiled"))
assert(not has_event(context_b.events, "cache-hit"))
searchers[3] = stock_c_searcher

local compiler_options = { correlate = false, useMetadata = false }
local cache = factory.new({
  fennel = fennel,
  path = source_path,
  cache_dir = work .. "/cache",
  compiler_options = compiler_options,
  tracked_dependencies = {
    ["demo.cacheable"] = { { path = macro_file, macro_module = "demo.macros" } },
  },
})
table.insert(searchers, 3, cache.searcher)
local cache_index = 3

local ok, value, trace = require_with_trace("demo.cacheable")
assert(ok, value)
assert(value == 6)
assert(not has_event(cache.events, "cache-hit"))
local selected = has_event(trace.events, "searcher-result", cache_index)
assert(selected and selected.outcome == "loader")
assert(has_event(trace.events, "loader-start", cache_index))
assert(has_event(cache.events, "source-compiled"))
assert(has_event(cache.events, "cache-write"))
local compiled_after_first = count_event(cache.events, "source-compiled")
if verbose then
  io.write("  custom searcher #", cache_index, ": compiled demo.cacheable -> 6\n")
end

rawset(package.loaded, "demo.cacheable", nil)
ok, value, trace = require_with_trace("demo.cacheable")
assert(ok, value)
assert(value == 6)
assert(has_event(cache.events, "cache-hit"))
assert(count_event(cache.events, "source-compiled") == compiled_after_first)
if verbose then
  io.write("  second require: cache hit -> 6\n")
end

-- A dependency array with a hole must bypass caching instead of silently
-- omitting a file from the fingerprint.
local malformed = factory.new({
  fennel = fennel,
  path = source_path,
  cache_dir = work .. "/cache",
  tracked_dependencies = { ["demo.cacheable"] = { [2] = macro_file } },
})
searchers[cache_index] = malformed.searcher
rawset(package.loaded, "demo.cacheable", nil)
ok, value, trace = require_with_trace("demo.cacheable")
assert(ok, value)
assert(value == 6)
local malformed_bypass = has_event(malformed.events, "cache-bypass")
assert(malformed_bypass and malformed_bypass.reason == "tracked dependencies contain a hole")
assert(not has_event(malformed.events, "cache-write"))
searchers[cache_index] = cache.searcher

-- A source change during compilation must not be written under the old key.
local race_file = work .. "/source/demo/race.fnl"
write_file(race_file, "41\n")
local race_fennel = {}
for key, item in next, fennel do race_fennel[key] = item end
local original_compile = fennel.compileString
local changed_during_compile = false
race_fennel.compileString = function(source, options)
  local output = original_compile(source, options)
  if not changed_during_compile then
    changed_during_compile = true
    write_file(race_file, "42\n")
  end
  return output
end
local race_cache = factory.new({
  fennel = race_fennel,
  path = source_path,
  cache_dir = work .. "/cache",
})
searchers[cache_index] = race_cache.searcher
ok, value, trace = require_with_trace("demo.race")
assert(ok, value)
assert(value == 41)
assert(has_event(race_cache.events, "cache-bypass"))
assert(not has_event(race_cache.events, "cache-write"))
rawset(package.loaded, "demo.race", nil)
ok, value, trace = require_with_trace("demo.race")
assert(ok, value)
assert(value == 42)
assert(has_event(race_cache.events, "cache-write"))
searchers[cache_index] = cache.searcher

-- Changing a macro file does not refresh Fennel's already-loaded macro table.
-- The cache must bypass that stale state and must not bless it as new output.
write_file(macro_file, "{:twice (fn [x] `(+ ,x ,x ,x))}\n")
rawset(package.loaded, "demo.cacheable", nil)
local writes_before_stale_macro = count_event(cache.events, "cache-write")
ok, value, trace = require_with_trace("demo.cacheable")
assert(ok, value)
assert(value == 6)
assert(has_event(cache.events, "cache-bypass"))
assert(count_event(cache.events, "cache-write") == writes_before_stale_macro)
if verbose then
  io.write("  changed macro with old macro cached: bypass -> 6\n")
end

-- Once the application clears Fennel's macro cache, compilation sees the new
-- source, writes a distinct artifact and returns the updated result.
rawset(fennel.macroLoaded, "demo.macros", nil)
rawset(package.loaded, "demo.cacheable", nil)
ok, value, trace = require_with_trace("demo.cacheable")
assert(ok, value)
assert(value == 9)
assert(has_event(cache.events, "cache-invalidated"))
assert(count_event(cache.events, "source-compiled") >= 2)
if verbose then
  io.write("  after clearing Fennel macro cache: recompiled -> 9\n")
end

local last_write = nil
for _, event in ipairs(cache.events) do
  if event.kind == "cache-write" and event.module == "demo.cacheable" then
    last_write = event
  end
end
assert(last_write and type(last_write.path) == "string")

-- Text inside a cache record must not be passed to either Lua compiler.
local record_file = assert(io.open(last_write.path, "rb"))
local record = assert(record_file:read("*a"))
assert(record_file:close())
local magic = "REQUIRE-LENS-FENNEL-1\n"
local length_end = assert(record:find("\n", #magic + 1, true))
local fingerprint_length = assert(tonumber(record:sub(#magic + 1, length_end - 1)))
local bytecode_start = length_end + 1 + fingerprint_length
assert(bytecode_start < #record)
local note = "-- plain text, not a binary chunk"
write_file(last_write.path, record:sub(1, bytecode_start - 1) .. note)
local load_attempted = false
local original_load, original_loadstring = load, loadstring
local function check_load(fn)
  return function(input, ...)
    if input == note then load_attempted = true; return nil, "text cache body" end
    return fn(input, ...)
  end
end
load = check_load(original_load)
if original_loadstring then loadstring = check_load(original_loadstring) end
rawset(package.loaded, "demo.cacheable", nil)
ok, value, trace = require_with_trace("demo.cacheable")
load, loadstring = original_load, original_loadstring
assert(not load_attempted)
assert(ok, value)
assert(value == 9)
assert(has_event(cache.events, "cache-corrupt"))

-- A malformed record header is also recovered without loading its contents.
last_write = nil
for _, event in ipairs(cache.events) do
  if event.kind == "cache-write" and event.module == "demo.cacheable" then
    last_write = event
  end
end
assert(last_write and type(last_write.path) == "string")
write_file(last_write.path, "corrupt cache bytes\n")
rawset(package.loaded, "demo.cacheable", nil)
ok, value, trace = require_with_trace("demo.cacheable")
assert(ok, value)
assert(value == 9)
local corruption_kinds = {}
for _, event in ipairs(cache.events) do
  if event.module == "demo.cacheable" then corruption_kinds[#corruption_kinds + 1] = event.kind end
end
assert(has_event(cache.events, "cache-corrupt"), table.concat(corruption_kinds, ","))

-- Compiler options are fingerprint inputs too.
compiler_options.correlate = true
rawset(package.loaded, "demo.cacheable", nil)
ok, value, trace = require_with_trace("demo.cacheable")
assert(ok, value)
assert(value == 9)
assert(count_event(cache.events, "cache-invalidated") >= 2)

-- Compilation errors remain errors; tracing is restored after the failure.
local invalid = assert(io.open(source_file, "wb"))
assert(invalid:write("(\n"))
assert(invalid:close())
rawset(package.loaded, "demo.cacheable", nil)
local before_errors = count_event(cache.events, "compile-error")
ok, value, trace = require_with_trace("demo.cacheable")
assert(not ok)
assert(count_event(cache.events, "compile-error") == before_errors + 1)
assert(trace.active == false)

-- A missing cache directory disables writes but does not prevent compilation.
local good = assert(io.open(source_file, "wb"))
assert(good:write("9\n"))
assert(good:close())
rawset(package.loaded, "demo.cacheable", nil)
table.remove(searchers, cache_index)
local unavailable = factory.new({
  fennel = fennel,
  path = source_path,
  cache_dir = work .. "/missing-cache-directory",
})
table.insert(searchers, cache_index, unavailable.searcher)
ok, value, trace = require_with_trace("demo.cacheable")
assert(ok, value)
assert(value == 9)
assert(has_event(unavailable.events, "cache-write-error"))
table.remove(searchers, cache_index)

do
  local loader = assert(cache.searcher("demo.baseline"))
  local source = work .. "/source/demo/baseline.fnl"
  local original_open, reads, closed = io.open, 0, false
  io.open = function(path, mode)
    if path ~= source or mode ~= "rb" then return original_open(path, mode) end
    return {
      read = function()
        reads = reads + 1
        if reads == 1 then return "42" end
        return nil, "test read error"
      end,
      close = function() closed = true; return true end,
    }
  end
  local loaded, err = pcall(loader)
  io.open = original_open
  assert(not loaded and tostring(err):find("test read error", 1, true) and closed)
end

do
  local limited = factory.new({
    fennel = fennel, path = source_path, cache_dir = work .. "/cache",
    cache_context = "bounded-history", event_limit = 2, history_limit = 1,
  })
  assert(assert(limited.searcher("demo.baseline"))() == "upstream-fennel")
  assert(assert(limited.searcher("demo.race"))() == 42)
  assert(limited.history_truncated and limited.events_truncated and limited.events_dropped > 0)
  assert(#limited.events == 2 and not limited.previous_fingerprints["demo.baseline"])
  assert(limited.previous_fingerprints["demo.race"])
  assert(assert(limited.searcher("demo.baseline"))() == "upstream-fennel")
  assert(limited.events[#limited.events].kind == "cache-hit")

  for _, label in ipairs({ "first", "second" }) do
    write_file(work .. "/source/demo/" .. label .. "_macro.fnl", "{:seven (fn [] 7)}")
    write_file(work .. "/source/demo/" .. label .. ".fnl",
      "(import-macros {: seven} :demo." .. label .. "_macro)\n(seven)")
  end
  local dependencies = {}
  for _, label in ipairs({ "first", "second" }) do
    dependencies["demo." .. label] = {{ macro_module = "demo." .. label .. "_macro",
      path = work .. "/source/demo/" .. label .. "_macro.fnl" }}
  end
  local macros = factory.new({
    fennel = fennel, path = source_path, cache_dir = work .. "/cache",
    tracked_dependencies = dependencies, history_limit = 1, cache_context = "macro-history",
  })
  assert(assert(macros.searcher("demo.first"))() == 7)
  assert(assert(macros.searcher("demo.second"))() == 7)
  assert(macros.history_truncated and not macros.known_macro_modules["demo.first_macro"])
  assert(macros.known_macro_modules["demo.second_macro"])
  local writes = count_event(macros.events, "cache-write")
  assert(assert(macros.searcher("demo.first"))() == 7)
  assert(has_event(macros.events, "cache-bypass") and not has_event(macros.events, "cache-hit"))
  assert(writes == 2 and count_event(macros.events, "cache-write") == writes)

  local tiny = factory.new({
    fennel = fennel, path = source_path, cache_dir = work .. "/cache",
    tracked_dependencies = dependencies, history_bytes = 1, event_limit = 0,
    cache_context = "macro-byte-budget",
  })
  rawset(fennel.macroLoaded, "demo.first_macro", nil)
  assert(assert(tiny.searcher("demo.first"))() == 7)
  assert(tiny.history_truncated and next(tiny.known_macro_modules) == nil)
  assert(next(tiny.previous_fingerprints) == nil)
  assert(#tiny.events == 0 and tiny.events_truncated and tiny.events_dropped > 0)
end

io.write("fennel integration: PASS ", _VERSION, " / ", tostring(fennel.version), "\n")
