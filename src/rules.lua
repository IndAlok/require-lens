-- Diagnostic policy: turn resolution and ELF/symbol evidence into Findings
-- and one Outcome. Exactly two ABI inference rules live here.

local elf = require("elf")
local util = require("util")
local bytecode = require("bytecode")
local source = require("source")

local M = {}

local CODE_ORDER = {
  ALREADY_LOADED = 1, PRELOADED = 2, LUA_FILE = 3, C_FILE = 4, SHADOWED = 5,
  NO_MATCH = 6, DIRECTORY_MATCH = 7, ELF_MISMATCH = 8, ENTRY_UNCONFIRMED = 9,
  ABI_IMPORT_HINT = 10, INSPECTION_LIMIT = 11, NATIVE_MISMATCH = 12,
}
M.CODE_ORDER = CODE_ORDER

local PRIMARY_PRIORITY = {
  ABI_IMPORT_HINT = 1, ELF_MISMATCH = 2, NATIVE_MISMATCH = 2, ENTRY_UNCONFIRMED = 3,
  DIRECTORY_MATCH = 4, INSPECTION_LIMIT = 5, NO_MATCH = 6, LUA_FILE = 7,
  C_FILE = 8, ALREADY_LOADED = 9, PRELOADED = 10, SHADOWED = 11,
}

M.ABI_RULES = {
  {
    versions = { ["Lua 5.4"] = true, ["Lua 5.5"] = true },
    import = "lua_newuserdata",
    headers = {
      "https://www.lua.org/source/5.4/lua.h.html",
      "https://www.lua.org/source/5.5/lua.h.html",
    },
    case = "R10",
  },
  {
    versions = { ["Lua 5.1"] = true, ["Lua 5.2"] = true, ["Lua 5.3"] = true },
    import = "lua_newuserdatauv",
    headers = {
      "https://www.lua.org/source/5.1/lua.h.html",
      "https://www.lua.org/source/5.2/lua.h.html",
      "https://www.lua.org/source/5.3/lua.h.html",
      "https://luajit.org/extensions.html",
    },
    case = "R11",
  },
}

local function puc_versions_from(first_missing)
  local versions = {}
  for minor = first_missing, 5 do versions["Lua 5." .. minor] = true end
  return versions
end

local function api_rule(import, versions, note)
  return {
    import = import,
    versions = versions,
    note = note,
  }
end

local function api_import_evidence(rule, ctx, path, prefix)
  return "Likely C API mismatch. The " .. prefix .. "'" .. path .. "' has a strong "
    .. "undefined import of " .. rule.import .. ". " .. rule.note .. " A source-level "
    .. "compatibility macro, when available, affects code rebuilt against those headers; "
    .. "it does not change this binary's import. A dependency or custom runtime may "
    .. "provide the symbol, and provider resolution was not established. This is a "
    .. "hypothesis, not an identified header version for " .. ctx.version .. "."
end

-- Targeted PUC Lua symbol removals/renames, checked against the pinned upstream
-- headers and compiled libraries. This is evidence for hypotheses, not a full
-- ABI catalogue; dependencies and custom runtimes may provide these symbols.
M.ABI_API_RULES = {
  api_rule("lua_getfenv", puc_versions_from(2),
    "PUC Lua 5.2 removed the function-environment API."),
  api_rule("lua_setfenv", puc_versions_from(2),
    "PUC Lua 5.2 removed the function-environment API."),
  api_rule("lua_cpcall", puc_versions_from(2),
    "PUC Lua 5.2 replaced this exported call with a compatibility macro."),
  api_rule("lua_equal", puc_versions_from(2), "PUC Lua 5.2 replaced this export with lua_compare."),
  api_rule("lua_lessthan", puc_versions_from(2), "PUC Lua 5.2 replaced this export with lua_compare."),
  api_rule("lua_objlen", puc_versions_from(2), "PUC Lua 5.2 replaced this export with lua_rawlen."),
  api_rule("lua_call", puc_versions_from(2), "PUC Lua 5.2 moved this call to lua_callk."),
  api_rule("lua_pcall", puc_versions_from(2), "PUC Lua 5.2 moved this call to lua_pcallk."),
  api_rule("lua_yield", puc_versions_from(2), "PUC Lua 5.2 moved this call to lua_yieldk."),
  api_rule("luaL_register", puc_versions_from(2),
    "PUC Lua 5.2 made luaL_register a source-level macro."),
  api_rule("luaL_openlib", puc_versions_from(4), "PUC Lua 5.4 removed luaL_openlib."),
  api_rule("lua_getuservalue", {
    ["Lua 5.1"] = true, ["Lua 5.4"] = true, ["Lua 5.5"] = true,
  }, "PUC Lua 5.4 maps rebuilt calls to lua_getiuservalue."),
  api_rule("lua_setuservalue", {
    ["Lua 5.1"] = true, ["Lua 5.4"] = true, ["Lua 5.5"] = true,
  }, "PUC Lua 5.4 maps rebuilt calls to lua_setiuservalue."),
  api_rule("lua_resetthread", {
    ["Lua 5.1"] = true, ["Lua 5.2"] = true, ["Lua 5.3"] = true, ["Lua 5.5"] = true,
  }, "PUC Lua 5.5 maps rebuilt calls to lua_closethread."),
}

local function searcher_name(stage)
  if stage == "c" then return "direct C searcher" end
  if stage == "croot" then return "all-in-one C searcher" end
  return stage .. " searcher"
end
M.searcher_name = searcher_name

local function module_label(name)
  if name == "lpeg" then return "LPeg" end
  if name == "lfs" then return "LuaFileSystem" end
  return "'" .. name .. "'"
end
M.module_label = module_label

local function quoted_metadata(value)
  return '"' .. util.json_escape(value) .. '"'
end

local function metadata_list(values)
  local items, used = {}, 2
  for index, value in ipairs(values) do
    local item = quoted_metadata(value)
    local added = #item + (#items > 0 and 2 or 0)
    if used + added > 4096 then
      items[#items + 1] = '"<truncated>"'
      return "[" .. table.concat(items, ", ") .. "]"
    end
    items[#items + 1] = item
    used = used + added
    if index == 64 then break end
  end
  return "[" .. table.concat(items, ", ") .. "]"
end

local function dynamic_metadata_note(parsed)
  if parsed == nil or not parsed.ok then
    local reason = parsed and parsed.reason or "backend does not collect ELF dynamic metadata"
    return " Direct ELF dynamic metadata is unavailable (" .. util.to_display(reason)
      .. "); dependency paths were not resolved."
  end
  if not parsed.has_dynamic then
    return " The file has no ELF dynamic section, so DT_NEEDED and embedded search-path "
      .. "metadata were unavailable; dependencies were not resolved."
  end

  local parts = { "DT_NEEDED=" .. metadata_list(parsed.needed) }
  if parsed.soname ~= nil then parts[#parts + 1] = "DT_SONAME=" .. quoted_metadata(parsed.soname) end
  if #parsed.rpath > 0 then parts[#parts + 1] = "DT_RPATH=" .. metadata_list(parsed.rpath) end
  if #parsed.runpath > 0 then parts[#parts + 1] = "DT_RUNPATH=" .. metadata_list(parsed.runpath) end
  if parsed.nodeflib then parts[#parts + 1] = "DT_FLAGS_1 includes NODEFLIB" end
  return " Direct ELF metadata (declarations only; full loader resolution is not established): "
    .. table.concat(parts, "; ") .. "."
end
M.dynamic_metadata_note = dynamic_metadata_note

local function embedded_dependency_note(parsed, object_path, adapter)
  if parsed == nil or not parsed.ok or #parsed.needed == 0
    or adapter.classify == nil then
    return ""
  end
  local analysis = elf.embedded_dependency_candidates(parsed, object_path)
  if not analysis.ok then return "" end

  local lines = {}
  local checked, omitted = 0, false
  for _, dependency in ipairs(analysis.dependencies) do
    if checked >= 8 then
      omitted = true
      break
    end
    local details = {}
    for _, candidate_path in ipairs(dependency.candidate_paths) do
      if checked >= 8 then
        omitted = true
        break
      end
      checked = checked + 1
      local candidate = adapter:classify(candidate_path)
      local status
      if type(candidate) == "table" and candidate.kind == "regular" and candidate.readable then
        status = "readable regular candidate; not loaded or selected"
      elseif type(candidate) == "table" and candidate.kind == "missing" then
        status = "not present at inspection time"
      elseif type(candidate) == "table" and candidate.kind == "unreadable" then
        status = "not readable at inspection time"
      else
        local kind = type(candidate) == "table" and candidate.kind or "unknown"
        status = "not classified (" .. tostring(kind) .. ")"
      end
      local shown = util.to_display(candidate_path)
      if #shown > 320 then
        local cut = 317
        while cut > 0 do
          local next_byte = shown:byte(cut + 1)
          if next_byte ~= nil and next_byte >= 0x80 and next_byte <= 0xBF then
            cut = cut - 1
          else
            break
          end
        end
        shown = shown:sub(1, cut) .. "..."
      end
      details[#details + 1] = shown .. ": " .. status
    end
    local line
    if #details > 0 then
      line = quoted_metadata(dependency.name) .. " => " .. table.concat(details, ", ")
    else
      line = quoted_metadata(dependency.name) .. " => no embedded candidate checked"
      if dependency.reason ~= nil then
        line = line .. " (" .. util.to_display(dependency.reason) .. ")"
      end
    end
    lines[#lines + 1] = line
  end
  if #lines == 0 then return "" end
  if omitted or analysis.truncated then lines[#lines + 1] = "<candidate list limited>" end
  for index, reason in ipairs(analysis.limitations) do
    if index > 4 then
      lines[#lines + 1] = "additional embedded path limitations omitted"
      break
    end
    lines[#lines + 1] = "limitation: " .. util.to_display(reason)
  end
  return " Embedded provider candidates (" .. analysis.search_tag .. ", static only): "
    .. table.concat(lines, "; ") .. ". Environment paths, loader-cache/default/hwcaps "
    .. "directories, secure-execution rules, libc-specific selection, and transitive "
    .. "dependencies were not checked; no provider was loaded."
end
M.embedded_dependency_note = embedded_dependency_note

local function sort_findings(findings)
  table.sort(findings, function(a, b)
    local ao = CODE_ORDER[a.code] or 99
    local bo = CODE_ORDER[b.code] or 99
    if ao ~= bo then return ao < bo end
    if a.evidence ~= b.evidence then return a.evidence < b.evidence end
    return a.action < b.action
  end)
end
M.sort_findings = sort_findings

function M.outcome_of(input)
  local established = input.selection == "established"
  if input.proven_failure and established and not input.has_relevant_limit then
    return "blocked"
  end
  if input.no_match and not input.has_relevant_limit then
    return "blocked"
  end
  if input.selection == "provisional" or input.has_uncertain_finding
    or input.has_relevant_limit or input.unknown_symbols then
    return "uncertain"
  end
  return "located"
end

local function add_finding(findings, pending_notes, code, confidence, evidence, action, consume)
  if consume and #pending_notes > 0 then
    evidence = table.concat(pending_notes) .. evidence
    for i = #pending_notes, 1, -1 do pending_notes[i] = nil end
  end
  findings[#findings + 1] = {
    code = code, confidence = confidence, evidence = evidence, action = action,
  }
end

local function empty_source_analysis(status, reason)
  local result = {
    status = status,
    method = "bounded-lexical-scan",
    complete = false,
    literal_requires = {},
    dynamic_calls = 0,
    unsupported_literals = 0,
    truncated = false,
  }
  if reason ~= nil then result.reason = reason end
  return result
end

local inspect_native

-- Diagnose a resolution. `runtime` carries the requested executable, version,
-- init-suppressed names, self ELF identity and any launcher/self limits.
function M.diagnose(ctx, resolution, adapter, runtime)
  runtime = runtime or {}
  local findings = {}
  local source_analysis = ctx.source_dependencies
    and empty_source_analysis("not_applicable") or nil
  local limits = {}
  local relevant_limits = {}
  for _, text in ipairs(resolution.limits or {}) do limits[#limits + 1] = text end
  for _, text in ipairs(runtime.limits or {}) do limits[#limits + 1] = text end
  for _, text in ipairs(resolution.relevant_limits or {}) do
    relevant_limits[#relevant_limits + 1] = text
  end

  local pending_notes = {}
  if resolution.loaded_false then
    pending_notes[#pending_notes + 1] = "package.loaded['" .. ctx.name
      .. "'] is false, and stock require ignores a false entry. "
  end
  if resolution.preload_non_function then
    pending_notes[#pending_notes + 1] = "package.preload['" .. ctx.name
      .. "'] is a " .. type(rawget(ctx.preload, ctx.name)) .. ", not a function; stock require "
      .. "does not treat that value as a loader. "
  end

  local function add(code, confidence, evidence, action, consume)
    add_finding(findings, pending_notes, code, confidence, evidence, action, consume)
  end
  local function add_limit(text, relevant)
    limits[#limits + 1] = text
    if relevant then relevant_limits[#relevant_limits + 1] = text end
  end
  local function add_relevant_limit_finding(text, action)
    add_limit(text, true)
    add("INSPECTION_LIMIT", "likely", text,
      action or "Inspect the named candidate or limit, then rerun the check.")
  end

  if #relevant_limits > 0 then
    add("INSPECTION_LIMIT", "likely",
      "A relevant inspection limit prevents a definite answer: " .. relevant_limits[1],
      "Resolve the named inspection limit, then rerun the check.")
  end
  if runtime.identity_limit ~= nil then
    add_relevant_limit_finding(runtime.identity_limit,
      "Pass the interpreter binary itself to --lua, not a wrapper or launcher, then rerun.")
  end
  if runtime.non_x86_limit ~= nil then add_limit(runtime.non_x86_limit, false) end
  if runtime.init_hook_limit ~= nil then add_limit(runtime.init_hook_limit, false) end
  if resolution.searchers_ok == false then
    add_relevant_limit_finding(
      "package." .. (ctx.profile and ctx.profile.searchers_field or "searchers")
        .. " does not contain exactly the four stock C searchers; "
        .. "this report models only the four stock searchers.",
      "Run against a stock standalone interpreter without custom searchers, then rerun.")
  end

  local selected_kind = resolution.selected_kind
  local has_uncertain_finding = false
  local unknown_symbols = false
  local proven_failure = false
  local no_match = false

  if selected_kind == "loaded" then
    add("ALREADY_LOADED", "observed",
      "package.loaded['" .. ctx.name .. "'] is already a truthy value in this "
        .. ctx.version .. " process; require returns it without running a loader.",
      "If this differs from your application, inspect that application's own "
        .. "package.loaded; Require Lens models a fresh process.", true)
  elseif selected_kind == "preload" then
    add("PRELOADED", "observed",
      "package.preload['" .. ctx.name .. "'] holds a function and "
        .. "package.loaded['" .. ctx.name .. "'] is not truthy; require would call "
        .. "that preload function. The function was not called by Require Lens.",
      "If this differs from your application, inspect what registers the preload "
        .. "function; Require Lens models a fresh process.", true)
  elseif selected_kind == "provisional" then
    has_uncertain_finding = true
    local winner = resolution.winner
    add("INSPECTION_LIMIT", "likely",
      "An earlier candidate could not be inspected, so '" .. (winner and winner.path or "")
        .. "' is only provisional; the actual winner could be the earlier candidate.",
      "Inspect or repair the earlier unreadable or special-file candidate, then rerun.", true)
  elseif selected_kind == nil then
    if resolution.no_match and #relevant_limits == 0 then
      no_match = true
      add("NO_MATCH", "observed",
        "Every modeled search stage was exhausted and no candidate is a readable file "
          .. "in this " .. ctx.version .. " process.",
        "Check the module name and the effective path/cpath of the interpreter named "
          .. "by --lua, then install the module into one of them.", true)
    else
      has_uncertain_finding = true
      local first = resolution.first_uninspectable
      local detail = (first and first.class.limit) or relevant_limits[1]
        or "an earlier candidate could not be inspected"
      add("INSPECTION_LIMIT", "likely", detail,
        "Inspect or repair the named candidate, then rerun the check.", true)
    end
  end

  local winner = resolution.winner
  if winner ~= nil then
    local class = winner.class or {}
    local path = winner.path
    local stage = winner.stage
    if class.kind == "dir" and selected_kind ~= "provisional" then
      proven_failure = true
      local action = winner.mark_present
        and "Replace the directory with the intended module file or adjust the search path."
        or "Add the '?' marker to the matching template so it names a file, then rerun."
      add("DIRECTORY_MATCH", "observed",
        "The " .. searcher_name(stage) .. " would select '" .. path .. "', but it is a "
          .. "directory. Stock Lua treats a readable directory as a match and then fails "
          .. "to load it.", action, true)
    elseif stage == "lua" and selected_kind ~= "provisional" then
      local bytecode_result = nil
      if selected_kind == "selected" then
        local prefix, read_err
        if type(adapter.read_prefix) == "function" then
          prefix, read_err = adapter:read_prefix(path, bytecode.PREFIX_BYTES)
        else
          read_err = "the platform adapter does not support bounded bytecode-prefix reads"
        end
        if prefix == nil then
          add_relevant_limit_finding("The selected Lua file '" .. path
            .. "' could not be checked for bytecode compatibility: " .. tostring(read_err),
            "Check that the selected file remains a readable regular file, then rerun.")
        else
          bytecode_result = bytecode.inspect(prefix, class.size, runtime)
        end
      end
      if bytecode_result == nil then
        add("LUA_FILE", "observed",
          "The Lua searcher selects '" .. path .. "'. The file was located only; its syntax, "
            .. "runtime errors and dependencies were not checked.",
          "Read that file or run the target interpreter's require to test it; Require Lens "
            .. "does not execute candidates.", true)
      elseif bytecode_result.kind == "source" then
        local source_result
        if type(adapter.compile_source) == "function" then
          source_result = adapter:compile_source(path, class.size, runtime.executable,
            class.identity, ctx.source_dependencies == true)
        else
          source_result = { kind = "unavailable", reason = "compile-only source inspection is unavailable" }
        end
        if source_result == nil or type(source_result) ~= "table" then
          source_result = { kind = "unavailable", reason = "compile-only source inspection returned no result" }
        end
        if ctx.source_dependencies then
          if source_result.kind == "ok" and type(source_result.analysis) == "table"
            and source_result.analysis.status == "partial" then
            source_analysis = source_result.analysis
          elseif source_result.kind == "ok" then
            source_analysis = empty_source_analysis("unavailable",
              "the packaged dependency scanner could not produce evidence")
          elseif source_result.kind == "syntax_error" then
            source_analysis = empty_source_analysis("unavailable",
              "source compilation failed; dependency scanning was skipped")
          elseif source_result.kind == "changed" then
            source_analysis = empty_source_analysis("unavailable",
              "the source changed during inspection")
          elseif source_result.kind == "too_large" then
            source_analysis = empty_source_analysis("unavailable",
              "the source exceeds the inspection budget")
          else
            source_analysis = empty_source_analysis("unavailable",
              "compile-only dependency analysis was unavailable")
          end
        end
        if source_result.kind == "ok" then
          add("LUA_FILE", "observed",
            "The Lua searcher selects '" .. path .. "'. The target runtime's compiler accepted "
              .. "the source syntax; the resulting chunk was not invoked. Runtime load-time "
              .. "errors and dependencies were not checked.",
            "Use an authorized runtime trace to observe module execution and dependencies.", true)
        elseif source_result.kind == "syntax_error" then
          proven_failure = true
          local line = source_result.line and (" at line " .. tostring(source_result.line)) or ""
          add("LUA_FILE", "observed",
            "The Lua searcher selects '" .. path .. "', but the target runtime's compiler "
              .. "rejects this source" .. line .. ". The chunk was not invoked.",
            "Correct the syntax for this interpreter or select a source file compatible "
              .. "with the target runtime.", true)
        elseif source_result.kind == "too_large" then
          add_relevant_limit_finding("The selected Lua source '" .. path
            .. "' exceeds the " .. source.MAX_BYTES .. " byte compile-only inspection budget.",
            "Review the source with the target interpreter or reduce the file size, then rerun.")
        elseif source_result.kind == "changed" then
          add_relevant_limit_finding("The selected Lua source '" .. path
            .. "' changed or could not be read consistently during compile-only inspection.",
            "Keep the file stable during inspection, then rerun the check.")
        else
          add_relevant_limit_finding("Syntax compatibility of the selected Lua source '" .. path
            .. "' is unknown: " .. tostring(source_result.reason or "the check was unavailable") .. ".",
            "Inspect it with the target interpreter after resolving the stated inspection limit.")
        end
      elseif bytecode_result.kind == "incompatible" then
        proven_failure = true
        add("LUA_FILE", "observed",
          "The Lua searcher selects '" .. path .. "'. " .. bytecode_result.message
            .. " No module code was executed.",
          "Regenerate the bytecode for this exact runtime and build, or provide source "
            .. "instead.", true)
      elseif bytecode_result.kind == "compatible" then
        add("LUA_FILE", "observed",
          "The Lua searcher selects '" .. path .. "'. " .. bytecode_result.message
            .. " No module code was executed.",
          "The header matches, but test the full chunk with the target interpreter; "
            .. "Require Lens does not load it.", true)
      else
        add_relevant_limit_finding("Bytecode compatibility of the selected Lua file '" .. path
          .. "' is unknown: " .. bytecode_result.message,
          "Inspect the bytecode with the target interpreter or regenerate it from source.")
      end
    elseif stage == "lua" and class.kind == "regular" then
      add("LUA_FILE", "observed",
        "The provisional Lua candidate '" .. path .. "' is a readable file. It was located "
          .. "only; no module code was run.",
        "Resolve the earlier inspection limit to establish the actual winner.", true)
    elseif (stage == "c" or stage == "croot") and class.kind == "regular" then
      local prefix = selected_kind == "provisional"
        and "provisional native candidate " or "selected file "
      local native = inspect_native(ctx, resolution, adapter, runtime, winner, prefix)
      for _, item in ipairs(native.findings) do
        add(item.code, item.confidence, item.evidence, item.action, item.consume_notes)
      end
      for _, text in ipairs(native.limits) do add_limit(text, false) end
      for _, text in ipairs(native.relevant_limits) do add_limit(text, true) end
      has_uncertain_finding = has_uncertain_finding or native.uncertain
      unknown_symbols = unknown_symbols or native.unknown_symbols
      if native.proven_failure then proven_failure = true end
      if stage == "croot" and native.entrypoint_found then
        selected_kind = "selected"
        resolution.selected_kind = "selected"
        resolution.selected = { stage = stage, path = path,
                                template_index = winner.template_index }
      end
    end
  end

  -- The C root searcher selects the first readable root-library template.
  -- Missing the requested symbol returns a searcher miss; a dependency may
  -- still provide that symbol, but later root templates are not tried.
  if winner == nil and #(resolution.root_candidates or {}) > 0 then
    local uncertain_before = resolution.first_uninspectable ~= nil
      or #relevant_limits > 0
    if uncertain_before then
      has_uncertain_finding = true
      local first = resolution.first_uninspectable
      local detail = first and first.class.limit
        or relevant_limits[1] or "an earlier candidate could not be inspected"
      add("INSPECTION_LIMIT", "likely",
        "A prior search candidate prevents a definite decision about the all-in-one C searcher: "
          .. detail,
        "Resolve the earlier inspection limit, then rerun the check.", true)
    end

    local root_uncertain = uncertain_before
    local root_stopped = false
    for _, candidate in ipairs(resolution.root_candidates) do
      if root_stopped then
        candidate.state = "shadowed"
      elseif candidate.class.kind == "dir" then
        if root_uncertain then
          candidate.state = "possible"
          has_uncertain_finding = true
          add("DIRECTORY_MATCH", "likely",
            "The all-in-one C searcher may reach directory '" .. candidate.path
              .. "' after an earlier candidate misses; loading it would fail.",
            "Replace the directory with the intended native library or adjust cpath.")
        else
          candidate.state = "selected"
          selected_kind = "selected"
          resolution.selected_kind = "selected"
          resolution.selected = { stage = "croot", path = candidate.path,
                                  template_index = candidate.template_index }
          proven_failure = true
          add("DIRECTORY_MATCH", "observed",
            "The all-in-one C searcher would select directory '" .. candidate.path
              .. "' as a root-library candidate and loading it would fail.",
            "Replace the directory with the intended native library or adjust cpath.", true)
        end
        root_stopped = true
      elseif candidate.class.kind == "regular" then
        local prefix = root_uncertain
          and "possible root-library candidate " or "root-library candidate "
        local native = inspect_native(ctx, resolution, adapter, runtime, candidate, prefix)
        for _, item in ipairs(native.findings) do
          add(item.code, item.confidence, item.evidence, item.action, item.consume_notes)
        end
        for _, text in ipairs(native.limits) do add_limit(text, false) end
        for _, text in ipairs(native.relevant_limits) do add_limit(text, true) end
        has_uncertain_finding = has_uncertain_finding or native.uncertain
        unknown_symbols = unknown_symbols or native.unknown_symbols
        proven_failure = proven_failure or native.proven_failure

        if native.entrypoint_found then
          if root_uncertain then
            candidate.state = "possible_selection"
            has_uncertain_finding = true
          else
            candidate.state = "selected"
            selected_kind = "selected"
            resolution.selected_kind = "selected"
            resolution.selected = { stage = "croot", path = candidate.path,
                                    template_index = candidate.template_index }
          end
          root_stopped = true
        elseif native.proven_failure then
          if root_uncertain then
            candidate.state = "possible"
            has_uncertain_finding = true
          else
            candidate.state = "selected"
            selected_kind = "selected"
            resolution.selected_kind = "selected"
            resolution.selected = { stage = "croot", path = candidate.path,
                                    template_index = candidate.template_index }
          end
          root_stopped = true
        else
          candidate.state = root_uncertain and "possible" or "entrypoint_unconfirmed"
          root_uncertain = true
          has_uncertain_finding = true
        end
      end
    end
    if selected_kind == "candidate_unconfirmed" then
      has_uncertain_finding = true
    end
  end

  local shadowed = {}
  for _, candidate in ipairs(resolution.candidates) do
    if candidate.state == "shadowed" then shadowed[#shadowed + 1] = candidate.path end
  end
  if #shadowed > 0 then
    add("SHADOWED", "observed",
      "Later readable candidates are shadowed in search order: "
        .. table.concat(shadowed, ", ") .. ".",
      "Remove or reorder the earlier path only if you intended a different copy to win.")
  end

  sort_findings(findings)
  local primary = nil
  for _, item in ipairs(findings) do
    if primary == nil or (PRIMARY_PRIORITY[item.code] or 99)
      < (PRIMARY_PRIORITY[primary.code] or 99) then
      primary = item
    end
  end

  local selection_for_outcome = nil
  if selected_kind == "selected" or selected_kind == "loaded"
    or selected_kind == "preload" then
    selection_for_outcome = "established"
  elseif selected_kind == "provisional" then
    selection_for_outcome = "provisional"
  elseif selected_kind == "candidate_unconfirmed" and proven_failure
    and not has_uncertain_finding and not unknown_symbols then
    selection_for_outcome = "established"
  end

  local outcome = M.outcome_of({
    selection = selection_for_outcome,
    proven_failure = proven_failure,
    no_match = no_match,
    has_relevant_limit = #relevant_limits > 0,
    has_uncertain_finding = has_uncertain_finding,
    unknown_symbols = unknown_symbols,
  })

  local report = {
    schema_version = ctx.source_dependencies and 2 or 1,
    module = ctx.name,
    runtime = {
      executable = ctx.executable or runtime.executable or "",
      version = ctx.version,
      runtime_name = runtime.runtime_name or ctx.version,
      family = runtime.family or "PUC Lua",
      implementation = runtime.implementation or "PUC Lua",
      integer_representation = runtime.integer_representation or "unknown",
      searchers_field = runtime.searchers_field or "searchers",
      model = "fresh-stock",
      init_suppressed = runtime.init_suppressed or {},
    },
    outcome = outcome,
    selected = nil,
    candidates = {},
    findings = findings,
    limits = limits,
    primary = primary and primary.code or nil,
  }
  if ctx.source_dependencies then report.source_analysis = source_analysis end
  if resolution.selected ~= nil then
    report.selected = { stage = resolution.selected.stage, path = resolution.selected.path }
  end
  for _, candidate in ipairs(resolution.candidates) do
    report.candidates[#report.candidates + 1] = {
      stage = candidate.stage, path = candidate.path, state = candidate.state,
    }
  end
  return report
end

-- Native inspection reads only the 20-byte header and readelf output.
inspect_native = function(ctx, resolution, adapter, runtime, winner, prefix)
  local result = {
    findings = {}, limits = {}, relevant_limits = {},
    uncertain = false, unknown_symbols = false, proven_failure = false,
    entrypoint_found = false,
  }
  local path = winner.path
  local stage = winner.stage
  local searcher = searcher_name(stage)
  local size = winner.class and winner.class.size

  local function finding(code, confidence, evidence, action, consume_notes)
    result.findings[#result.findings + 1] = {
      code = code, confidence = confidence, evidence = evidence, action = action,
      consume_notes = consume_notes,
    }
  end

  if size ~= nil and size > 64 * 1024 * 1024 then
    result.uncertain = true
    result.relevant_limits[#result.relevant_limits + 1] = "Native candidate '" .. path
      .. "' is " .. size .. " bytes, over the 64 MiB inspection budget; ELF and "
      .. "dynamic-symbol inspection were skipped."
    finding("INSPECTION_LIMIT", "likely",
      "Native candidate '" .. path .. "' exceeds the 64 MiB inspection budget, so its "
        .. "ELF identity and dynamic symbols were not inspected.",
      "Inspect this file with readelf directly or use a smaller module, then rerun.", true)
    return result
  end

  local status, detail
  if adapter.native_identity then status, detail = adapter:native_identity(path) end
  if status and status ~= "elf" then
    if status == "symbols" then
      local table_name, exports, imports = detail:match("^([^|]+)|([^|]*)|([^|]*)$")
      if not table_name then
        result.uncertain = true
        finding("INSPECTION_LIMIT", "likely", "Native symbol metadata was malformed.",
          "Inspect the exports with the target platform's binary tools.", true)
        return result
      end
      local exported = {}
      for symbol in exports:gmatch("[^,]+") do exported[symbol] = true end
      local entry = exported[resolution.entry_point] and resolution.entry_point
      if not entry and resolution.fallback_entry_point
        and exported[resolution.fallback_entry_point] then
        entry = resolution.fallback_entry_point
      end
      if entry then
        result.entrypoint_found = true
        finding("C_FILE", "observed",
          "The " .. prefix .. "'" .. path .. "' lists " .. entry
            .. " in its " .. table_name .. ". Loader behavior was not exercised.",
          "Use this path to identify the active installation.", true)
      else
        result.uncertain = true
        finding("ENTRY_UNCONFIRMED", "likely",
          "The " .. prefix .. "'" .. path .. "' does not list " .. resolution.entry_point
            .. " in its " .. table_name .. "."
            .. (table_name:sub(1, 2) == "PE" and " Windows needs a named DLL export (possibly forwarded)."
              or " A dependency may supply the entry point.")
            .. (resolution.bytecode_entry_point and " Embedded LuaJIT bytecode was not checked." or ""),
          "Check the native build and exported entry points for " .. ctx.version .. ".", true)
      end
      local imported = {}
      for symbol in imports:gmatch("[^,]+") do imported[symbol] = true end
      for _, rule in ipairs(M.ABI_RULES) do
        if rule.versions[ctx.version] and imported[rule.import] then
          result.uncertain = true
          finding("ABI_IMPORT_HINT", "likely",
            "The " .. prefix .. "'" .. path .. "' imports " .. rule.import
              .. ", an API associated with a different Lua version. "
              .. "A compatibility shim or dependency could provide it.",
            "Check the Lua headers and runtime library used to build this module.")
        end
      end
      if runtime.family == "PUC Lua" then
        for _, rule in ipairs(M.ABI_API_RULES) do
          if rule.versions[ctx.version] and imported[rule.import] then
            result.uncertain = true
            finding("ABI_IMPORT_HINT", "likely",
              api_import_evidence(rule, ctx, path, prefix),
              "Check the target runtime's actual exports and linked providers. Rebuild "
                .. "against its headers if no compatible provider supplies this symbol.")
          end
        end
      end
      return result
    end
    result.proven_failure = status == "mismatch"
    result.uncertain = not result.proven_failure
    local code = result.proven_failure and "NATIVE_MISMATCH" or "INSPECTION_LIMIT"
    local confidence = result.proven_failure and "observed" or "likely"
    local action = result.proven_failure
      and "Install a native module built for the target interpreter and architecture."
      or "Check the module exports and Lua ABI with the platform's binary tools."
    finding(code, confidence, "Native candidate '" .. path .. "': " .. detail, action, true)
    return result
  end

  local bytes, read_err = adapter:read_header(path)
  if bytes == nil then
    result.uncertain = true
    result.relevant_limits[#result.relevant_limits + 1] = "The 20-byte ELF header of '"
      .. path .. "' could not be read: " .. tostring(read_err)
    finding("INSPECTION_LIMIT", "likely",
      "The ELF header of '" .. path .. "' could not be read: " .. tostring(read_err),
      "Check the file's readability and rerun the check.", true)
    return result
  end
  local id = elf.identify(bytes)
  if id.kind == "not_elf" then
    result.proven_failure = true
    finding("ELF_MISMATCH", "observed",
      "The " .. prefix .. "'" .. path .. "' is not an ELF object; it cannot serve as a "
        .. "stock Linux Lua shared object.",
      "Replace or rebuild this file as a shared object for " .. ctx.version .. ".", true)
    return result
  end
  if id.kind == "malformed" then
    result.uncertain = true
    finding("ELF_MISMATCH", "likely",
      "The " .. prefix .. "'" .. path .. "' starts with ELF magic but has a malformed "
        .. "or incomplete identification (" .. id.reason .. ").",
      "Obtain a complete shared object rebuilt for " .. ctx.version .. ", then rerun.", true)
    return result
  end

  local self_id = runtime.self_id
  if self_id == nil or self_id.kind ~= "ok" then
    result.uncertain = true
    result.relevant_limits[#result.relevant_limits + 1] = "The ELF header of the "
      .. "running interpreter (/proc/self/exe) could not be read, so the native "
      .. "candidate cannot be compared with it."
    finding("INSPECTION_LIMIT", "likely",
      "The running interpreter's ELF identity is unavailable, so '" .. path
        .. "' cannot be checked against it.",
      "Run on a Linux system where /proc/self/exe is readable, then rerun.", true)
    return result
  end

  local comparison = elf.compare_identity(id, self_id)
  if not comparison.matches then
    result.proven_failure = true
    local parts = {}
    for _, diff in ipairs(comparison.differences) do
      parts[#parts + 1] = diff.field .. " " .. diff.candidate
        .. " (interpreter " .. diff.self .. ")"
    end
    finding("ELF_MISMATCH", "observed",
      "The " .. prefix .. "'" .. path .. "' does not match the running interpreter: "
        .. table.concat(parts, ", ") .. ".",
      "Rebuild the module for " .. ctx.version .. " on this "
        .. elf.machine_name(self_id.e_machine) .. " " .. elf.class_name(self_id.class)
        .. " interpreter, or point the path at the matching build.", true)
    return result
  end
  if not comparison.is_dyn then
    result.proven_failure = true
    finding("ELF_MISMATCH", "observed",
      "The " .. prefix .. "'" .. path .. "' has ELF type " .. elf.type_name(id.e_type)
        .. " (" .. id.e_type .. "), not ET_DYN (3); stock Lua needs a shared object.",
      "Rebuild the module as a shared library (for example, gcc -shared -fPIC) for "
        .. ctx.version .. ".", true)
    return result
  end

  local wanted = { ["lua_newuserdata"] = true, ["lua_newuserdatauv"] = true }
  for _, rule in ipairs(M.ABI_API_RULES) do wanted[rule.import] = true end
  wanted[resolution.entry_point] = true
  if resolution.bytecode_entry_point then wanted[resolution.bytecode_entry_point] = true end
  if resolution.fallback_entry_point ~= nil then
    wanted[resolution.fallback_entry_point] = true
  end
  local parsed = elf.parse_dynsyms(adapter:readelf_dynsyms(path), wanted)
  if not parsed.ok then
    result.uncertain = true
    result.unknown_symbols = true
    result.relevant_limits[#result.relevant_limits + 1] =
      "Dynamic symbol inspection of '" .. path .. "' failed: " .. parsed.reason .. "."
    finding("INSPECTION_LIMIT", "likely",
      "GNU readelf could not provide a usable dynamic symbol table for '" .. path
        .. "': " .. parsed.reason .. ".",
      "Check that GNU readelf can read this file and rerun; do not treat the file as verified.",
      true)
    return result
  end

  local dynamic_note = ""
  if adapter.readelf_dynamic ~= nil then
    local dynamic = elf.parse_dynamic(adapter:readelf_dynamic(path))
    dynamic_note = dynamic_metadata_note(dynamic)
      .. embedded_dependency_note(dynamic, path, adapter)
  end

  local entry = elf.find_entry(parsed.rows, resolution.entry_point,
    resolution.fallback_entry_point)
  local embedded
  if resolution.bytecode_entry_point then
    for _, row in ipairs(parsed.rows) do
      if row.name == resolution.bytecode_entry_point and elf.is_defined(row)
        and row.type == "OBJECT" and (row.bind == "GLOBAL" or row.bind == "WEAK")
        and (row.vis == "DEFAULT" or row.vis == "PROTECTED")
        and (row.version == nil or row.version:sub(1, 2) == "@@") then
        embedded = row.name
        break
      end
    end
  end
  if entry.status == "ok" then
    result.entrypoint_found = true
    local note = ""
    if entry.entry == resolution.fallback_entry_point
      and resolution.fallback_entry_point ~= nil then
      note = " The primary spelling '" .. resolution.entry_point
        .. "' is not established by this file; only if runtime lookup fails does Lua try the "
        .. "compatibility spelling '" .. resolution.fallback_entry_point .. "'."
    end
    finding("C_FILE", "observed",
      "The " .. prefix .. "'" .. path .. "' exports " .. entry.entry .. " (" .. searcher
        .. "). The file has a matching ELF header and type ET_DYN; ET_DYN alone does not "
        .. "prove that it loads." .. note .. dynamic_note,
      "Use this path to identify the active install tree. 'located' is a static "
        .. "preflight result; no module code was run.", true)
  elseif embedded then
    result.uncertain = true
    finding("C_FILE", "observed",
      "The " .. prefix .. "'" .. path .. "' exports LuaJIT embedded bytecode data " .. embedded
        .. ". LuaJIT can use it when C entry lookup fails. The data was not loaded or validated."
        .. dynamic_note,
      "If the module fails, check the bytecode producer and target LuaJIT build.", true)
  else
    result.uncertain = true
    local detail
    if entry.status == "unusual" then
      local row = nil
      for _, candidate_row in ipairs(parsed.rows) do
        if candidate_row.name == entry.entry then row = candidate_row; break end
      end
      local attrs = row and ("type=" .. row.type .. ", binding=" .. row.bind
        .. ", visibility=" .. row.vis .. ", section=" .. row.ndx
        .. (row.version and (", version=" .. row.version) or "")) or "an unusual symbol"
      detail = "The " .. prefix .. "'" .. path .. "' has a symbol named " .. entry.entry
        .. " with " .. attrs .. "; stock Lua expects an ordinary public defined "
        .. "GLOBAL/WEAK FUNC of DEFAULT/PROTECTED visibility. This file's own table "
        .. "does not establish that entry point; a dependency could supply a usable "
        .. "symbol at run time."
    elseif entry.status == "undefined" then
      detail = "The " .. prefix .. "'" .. path .. "' has " .. entry.entry
        .. " only as an undefined symbol in its own dynamic table. A dependency could "
        .. "supply it at run time, so the entry point is not established."
    elseif stage == "croot" then
      detail = "The " .. prefix .. "'" .. path .. "' is a root-library candidate for the "
        .. "all-in-one C searcher, but its own dynamic symbol table does not establish "
        .. entry.entry
        .. " for the requested submodule. A root library is only a match when it "
        .. "provides the full submodule entry point. The searcher may still find a "
        .. "dependency-provided symbol; otherwise it returns a miss and later searchers run."
    else
      detail = "The " .. prefix .. "'" .. path .. "' does not export " .. entry.entry
        .. " in its own dynamic symbol table. The direct C searcher stops at this candidate. The symbol may be supplied "
        .. "by a dependency at run time; this file's own table does not establish it."
    end
    if resolution.bytecode_entry_point then
      detail = detail .. " No usable LuaJIT bytecode data export named "
        .. resolution.bytecode_entry_point .. " was established either."
    end
    finding("ENTRY_UNCONFIRMED", "likely", detail .. dynamic_note,
      "Check the module's build and exported entry points for " .. ctx.version
        .. "; do not infer a header version from this alone.", true)
  end

  for _, rule in ipairs(M.ABI_RULES) do
    if rule.versions[ctx.version] then
      for _, row in ipairs(parsed.rows) do
        if row.name == rule.import and elf.is_strong_undefined_import(row) then
          result.uncertain = true
          local evidence
          if rule.import == "lua_newuserdata" then
            evidence = "Likely C API mismatch. The " .. prefix .. "'" .. path
              .. "' has a strong undefined import of lua_newuserdata. A standard "
              .. ctx.version
              .. " build uses lua_newuserdatauv for this operation, so the import "
              .. "likely reflects a build against older C API headers. A custom "
              .. "compatibility shim or a dependency could change runtime behavior; "
              .. "this is a hypothesis, not an identified header version."
          else
            evidence = "Likely C API mismatch. The " .. prefix .. "'" .. path
              .. "' has a strong undefined import of lua_newuserdatauv. This API was "
              .. "introduced in PUC Lua 5.4 and is not provided by stock PUC Lua 5.1 "
              .. "through 5.3 or LuaJIT 2.1, so the import likely reflects a build "
              .. "against newer C "
              .. "API headers. A custom compatibility shim or a dependency could "
              .. "change runtime behavior; this is a hypothesis, not an identified "
              .. "header version."
          end
          finding("ABI_IMPORT_HINT", "likely", evidence,
            "Rebuild " .. module_label(ctx.name) .. " with the headers for this "
              .. "interpreter and rerun the check.")
        end
      end
    end
  end

  if runtime.family == "PUC Lua" then
    for _, rule in ipairs(M.ABI_API_RULES) do
      if rule.versions[ctx.version] then
        for _, row in ipairs(parsed.rows) do
          if row.name == rule.import and elf.is_strong_undefined_import(row) then
            result.uncertain = true
            finding("ABI_IMPORT_HINT", "likely",
              api_import_evidence(rule, ctx, path, prefix),
              "Check the target runtime's actual exports and linked providers. Rebuild "
                .. "against its headers if no compatible provider supplies this symbol.")
          end
        end
      end
    end
  end

  return result
end

M.inspect_native = inspect_native

return M
