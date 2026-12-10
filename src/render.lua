-- Deterministic text and JSON renderers. Both consume one Report record.

local util = require("util")
local raw_next = next
local type_value = type

local M = {}

local CODE_ORDER = {
  ALREADY_LOADED = 1, PRELOADED = 2, LUA_FILE = 3, C_FILE = 4, SHADOWED = 5,
  NO_MATCH = 6, DIRECTORY_MATCH = 7, ELF_MISMATCH = 8, ENTRY_UNCONFIRMED = 9,
  ABI_IMPORT_HINT = 10, INSPECTION_LIMIT = 11,
}

local function q(value)
  local body = util.json_escape(value)
  return '"' .. body .. '"'
end

local function q_with_invalid(value)
  local body, invalid = util.json_escape(value)
  return '"' .. body .. '"', invalid
end

local function string_array(values)
  if #values == 0 then
    return "[]"
  end
  local parts = {}
  for _, value in ipairs(values) do
    parts[#parts + 1] = q(value)
  end
  return "[" .. table.concat(parts, ", ") .. "]"
end

local function sorted_copy(findings)
  local copy = {}
  for i, finding in ipairs(findings) do copy[i] = finding end
  table.sort(copy, function(a, b)
    local ao = CODE_ORDER[a.code] or 99
    local bo = CODE_ORDER[b.code] or 99
    if ao ~= bo then return ao < bo end
    if a.evidence ~= b.evidence then return a.evidence < b.evidence end
    return a.action < b.action
  end)
  return copy
end

local function append_path_fields(lines, indent, key, value, comma, redact)
  local encoded, invalid = q_with_invalid(value)
  lines[#lines + 1] = indent .. '"' .. key .. '": ' .. encoded
    .. (invalid and not redact
      and (",\n" .. indent .. '"' .. key .. '_hex": "' .. util.hex(value) .. '"') or "")
    .. (comma and "," or "")
end

local function path_boundary(value, index, prefix)
  local before = index > 1 and value:sub(index - 1, index - 1) or ""
  local after = value:sub(index + #prefix, index + #prefix)
  local starts_at_boundary = before == "" or before:match("[%s\"'(<%[{=:,;]") ~= nil
  local ends_at_boundary = prefix:sub(-1) == "/" or prefix:sub(-1) == "\\"
    or after == "" or after == "/" or after == "\\"
  return starts_at_boundary and ends_at_boundary
end

local function replace_prefix(value, prefix, replacement)
  if prefix == "" then return value end
  local pieces, from, search_from = {}, 1, 1
  local windows_path = prefix:match("^[A-Za-z]:[/\\]") ~= nil
    or prefix:sub(1, 2) == "\\\\"
  local compare_value = windows_path and value:gsub("/", "\\"):lower() or value
  local compare_prefix = windows_path and prefix:gsub("/", "\\"):lower() or prefix
  while true do
    local first = compare_value:find(compare_prefix, search_from, true)
    if first == nil then break end
    if path_boundary(value, first, prefix) then
      pieces[#pieces + 1] = value:sub(from, first - 1)
      pieces[#pieces + 1] = replacement
      from = first + #prefix
      search_from = from
    else
      search_from = first + #prefix
    end
  end
  if from == 1 then return value end
  pieces[#pieces + 1] = value:sub(from)
  return table.concat(pieces)
end

local function replace_all(value, needle, replacement)
  if needle == "" then return value end
  local pieces, from, search_from = {}, 1, 1
  while true do
    local first = value:find(needle, search_from, true)
    if first == nil then break end
    pieces[#pieces + 1] = value:sub(from, first - 1)
    pieces[#pieces + 1] = replacement
    from = first + #needle
    search_from = from
  end
  if from == 1 then return value end
  pieces[#pieces + 1] = value:sub(from)
  return table.concat(pieces)
end

local function parent_path(path)
  if type_value(path) ~= "string" then return nil end
  local slash = 0
  for index = 1, #path do
    local byte = path:sub(index, index)
    if byte == "/" or byte == "\\" then slash = index end
  end
  if slash == 3 and path:match("^[A-Za-z]:[/\\]") then
    return path:sub(1, 3)
  end
  if slash <= 1 then return nil end
  return path:sub(1, slash - 1)
end

local function normalized_root(path)
  if type_value(path) ~= "string" or path == "" then return nil end
  local root = path:gsub("[/\\]+$", "")
  if root == "" then return nil end
  if root:match("^[A-Za-z]:$") then root = root .. path:sub(-1) end
  return root
end

local function path_is_within(path, root)
  if type_value(path) ~= "string" or type_value(root) ~= "string" then return false end
  local windows_path = root:match("^[A-Za-z]:[/\\]") ~= nil
    or root:sub(1, 2) == "\\\\"
  local lhs, rhs = path, root
  if windows_path then
    lhs, rhs = lhs:gsub("/", "\\"):lower(), rhs:gsub("/", "\\"):lower()
  end
  if lhs == rhs then return true end
  if lhs:sub(1, #rhs) ~= rhs then return false end
  if rhs:sub(-1) == "/" or rhs:sub(-1) == "\\" then return true end
  local boundary = lhs:sub(#rhs + 1, #rhs + 1)
  return boundary == "/" or boundary == "\\"
end

local REDACTION_MAX_STRING = 65536
local REDACTION_MAX_PATHS = 2048
local REDACTION_MAX_NODES = 10000

local function remember_path(path, paths, budget)
  if paths[path] then return true end
  if not budget.all[path] then
    budget.count = budget.count + 1
    if budget.count > REDACTION_MAX_PATHS then return false end
    budget.all[path] = true
  end
  paths[path] = true
  return true
end

local function collect_text_paths(value, paths, budget)
  if #value > REDACTION_MAX_STRING then return false end
  local function boundary_before(index)
    if index == 1 then return true end
    local before = value:sub(index - 1, index - 1)
    return before:match("[%s\"'(<%[{=:,;]") ~= nil
  end
  local function add_matches(pattern, prefix_length)
    local search_from = 1
    while search_from <= #value do
      local first, last, _, path = value:find(pattern, search_from)
      if first == nil then break end
      if boundary_before(first) then
        while #path > prefix_length
          and path:sub(-1):match("[,;:%)%]%}]") do
          path = path:sub(1, -2)
        end
        if #path > prefix_length and not remember_path(path, paths, budget) then return false end
        search_from = math.max(last + 1, first + 1)
      else
        -- Keep scanning inside the match: a relative token such as
        -- `$ORIGIN/lib:/private/path` contains a later absolute path.
        search_from = first + 1
      end
    end
    return true
  end
  if not add_matches("()(/[^%s\"'<>]+)", 1) then return false end
  if not add_matches("()([A-Za-z]:[/\\][^%s\"'<>]+)", 3) then return false end

  local search_from = 1
  while search_from <= #value do
    local first = value:find("\\\\", search_from, true)
    if first == nil then break end
    if boundary_before(first) then
      local last = first + 2
      while last <= #value and not value:sub(last, last):match("[%s\"'<>]") do
        last = last + 1
      end
      local path = value:sub(first, last - 1)
      while #path > 2 and path:sub(-1):match("[,;:%)%]%}]") do path = path:sub(1, -2) end
      if #path > 2 and not remember_path(path, paths, budget) then return false end
      search_from = math.max(last, first + 2)
    else
      search_from = first + 2
    end
  end
  return true
end

local function sensitive_label(label)
  local compact = label:lower():gsub("[^%w]", "")
  return compact:find("secret", 1, true) ~= nil
    or compact:find("password", 1, true) ~= nil
    or compact:find("passwd", 1, true) ~= nil
    or compact:find("token", 1, true) ~= nil
    or compact:find("credential", 1, true) ~= nil
    or compact:find("apikey", 1, true) ~= nil
    or compact:find("privatekey", 1, true) ~= nil
    or compact == "authorization"
end

local function redact_sensitive_values(value)
  value = value:gsub("([Bb][Ee][Aa][Rr][Ee][Rr]%s+)[%w%._~%+/%-]+=*",
    "%1<redacted>")
  value = value:gsub('"([%w_%-]+)"([%s]*[:=][%s]*)"([^\"]*)"',
    function(label, separator)
      if sensitive_label(label) then return '"' .. label .. '"' .. separator .. '"<redacted>"' end
      return nil
    end)
  value = value:gsub("'([%w_%-]+)'([%s]*[:=][%s]*)'([^']*)'",
    function(label, separator)
      if sensitive_label(label) then return "'" .. label .. "'" .. separator .. "'<redacted>'" end
      return nil
    end)
  value = value:gsub("([%w_%-]+)([%s]*[:=][%s]*)([^%s,;]+)",
    function(label, separator)
      if sensitive_label(label) then return label .. separator .. "<redacted>" end
      return nil
    end)
  return value
end

function M.redact(report, context)
  if context == nil then context = {} end
  if type_value(context) ~= "table" then return nil, "redaction context is not a table" end
  local exact, field_paths, embedded_paths, prefixes = {}, {}, {}, {}
  if type_value(report) ~= "table" then return nil, "report is not a table" end
  local seen, visits = {}, 0
  local path_budget = { all = {}, count = 0 }
  local function collect(value, key, depth)
    if depth > 32 or visits > REDACTION_MAX_NODES then return false end
    if type_value(value) == "table" then
      if seen[value] then return true end
      seen[value] = true
      for child_key, child in raw_next, value do
        if type_value(child_key) == "string"
          and not collect(child_key, nil, depth + 1) then return false end
        if not collect(child, child_key, depth + 1) then return false end
      end
    elseif type_value(value) == "string" then
      if (key == "path" or key == "executable") and value ~= "" then
        if #value > REDACTION_MAX_STRING
          or not remember_path(value, field_paths, path_budget) then return false end
      end
      if not collect_text_paths(value, embedded_paths, path_budget) then return false end
    end
    visits = visits + 1
    return visits <= REDACTION_MAX_NODES
  end
  if not collect(report, nil, 0) then
    return nil, "report exceeds the redaction input budget"
  end

  local runtime = rawget(report, "runtime")
  local runtime_executable = type_value(runtime) == "table"
    and rawget(runtime, "executable") or nil
  local context_home = rawget(context, "home")
  local context_userprofile = rawget(context, "userprofile")
  local context_cwd = rawget(context, "cwd")
  local context_interpreter = rawget(context, "interpreter")
  local roots = {}
  local supplied = {
    { context_home, "<home>" },
    { context_userprofile, "<home>" },
    { context_cwd, "<project>" },
    { parent_path(context_interpreter or runtime_executable), "<interpreter-dir>" },
  }
  for _, item in ipairs(supplied) do
    local root = normalized_root(item[1])
    if root ~= nil and root ~= "." then
      prefixes[root] = item[2]
      local category = item[2] == "<home>" and "home-path"
        or item[2] == "<project>" and "project-path" or "interpreter-path"
      roots[#roots + 1] = { path = root, replacement = item[2], category = category }
    end
  end
  table.sort(roots, function(a, b)
    if #a.path ~= #b.path then return #a.path > #b.path end
    local priority = { ["<interpreter-dir>"] = 3, ["<project>"] = 2, ["<home>"] = 1 }
    return priority[a.replacement] > priority[b.replacement]
  end)

  local ordered_fields, ordered_embedded, ordered_directories = {}, {}, {}
  local directories = {}
  for path in raw_next, field_paths do
    ordered_fields[#ordered_fields + 1] = path
    local parent = normalized_root(parent_path(path))
    if parent ~= nil then directories[parent] = true end
  end
  for path in raw_next, embedded_paths do ordered_embedded[#ordered_embedded + 1] = path end
  table.sort(ordered_fields)
  table.sort(ordered_embedded)
  for path in raw_next, directories do ordered_directories[#ordered_directories + 1] = path end
  table.sort(ordered_directories)

  local category_index = { ["home-path"] = 0, ["project-path"] = 0,
    ["interpreter-path"] = 0, path = 0 }
  local all_paths = {}
  for _, path in ipairs(ordered_fields) do all_paths[path] = true end
  for _, path in ipairs(ordered_embedded) do all_paths[path] = true end
  local ordered_all = {}
  for path in raw_next, all_paths do ordered_all[#ordered_all + 1] = path end
  table.sort(ordered_all)
  for _, path in ipairs(ordered_all) do
    if path == runtime_executable then
      exact[path] = "<interpreter>"
    else
      local category = "path"
      for _, root in ipairs(roots) do
        if path_is_within(path, root.path) then category = root.category; break end
      end
      category_index[category] = category_index[category] + 1
      exact[path] = "<" .. category .. "-" .. category_index[category] .. ">"
    end
  end

  local directory_index = { ["home-dir"] = 0, ["project-dir"] = 0,
    ["interpreter-dir"] = 0, ["path-dir"] = 0 }
  for _, path in ipairs(ordered_directories) do
    local category = "path-dir"
    local is_context_root = false
    for _, root in ipairs(roots) do
      if path == root.path then
        is_context_root = true
        break
      elseif path_is_within(path, root.path) then
        category = root.category:gsub("%-path$", "-dir")
        break
      end
    end
    if not is_context_root then
      directory_index[category] = directory_index[category] + 1
      prefixes[path] = "<" .. category .. "-" .. directory_index[category] .. ">"
    end
  end

  local function ordered_replacements(source)
    local replacements = {}
    for path in raw_next, source do
      if exact[path] ~= nil then replacements[#replacements + 1] = { path, exact[path] } end
    end
    table.sort(replacements, function(a, b)
      if #a[1] ~= #b[1] then return #a[1] > #b[1] end
      return a[1] < b[1]
    end)
    return replacements
  end
  local ordered_field_replacements = ordered_replacements(field_paths)
  local ordered_embedded_replacements = ordered_replacements(embedded_paths)

  local ordered_prefixes = {}
  for prefix, replacement in raw_next, prefixes do
    ordered_prefixes[#ordered_prefixes + 1] = { prefix, replacement }
  end
  table.sort(ordered_prefixes, function(a, b)
    if #a[1] ~= #b[1] then return #a[1] > #b[1] end
    return a[1] < b[1]
  end)

  local module_replacements = {}
  local schema_version = rawget(report, "schema_version")
  if schema_version == 2 or schema_version == 3 or schema_version == 4 then
    local module_names = {}
    local used_module_names = {}
    local top_module = rawget(report, "module")
    if type_value(top_module) == "string" then used_module_names[top_module] = true end
    local source_analysis = rawget(report, "source_analysis")
    local dependencies = type_value(source_analysis) == "table"
      and rawget(source_analysis, "literal_requires") or nil
    if type_value(dependencies) == "table" then
      for _, dependency in raw_next, dependencies do
        local name = type_value(dependency) == "table" and rawget(dependency, "module") or nil
        if type_value(name) == "string" then used_module_names[name] = true end
      end
    end
    local graph = rawget(report, "dependency_graph")
    local graph_nodes = type_value(graph) == "table" and rawget(graph, "nodes") or nil
    if type_value(graph_nodes) == "table" then
      for _, graph_node in raw_next, graph_nodes do
        local name = type_value(graph_node) == "table"
          and rawget(graph_node, "module") or nil
        if type_value(name) == "string" then used_module_names[name] = true end
      end
    end
    for name in raw_next, used_module_names do module_names[#module_names + 1] = name end
    table.sort(module_names)
    local prefix, suffix = "__rl_redacted_module_", ""
    local collision = true
    while collision do
      collision = false
      for index = 1, #module_names do
        if used_module_names[prefix .. suffix .. tostring(index)] then
          collision = true
          suffix = suffix .. "_"
          break
        end
      end
    end
    for index, name in ipairs(module_names) do
      module_replacements[name] = prefix .. suffix .. tostring(index)
    end
  end

  local function redact_string(value)
    for _, item in ipairs(ordered_field_replacements) do
      value = replace_all(value, item[1], item[2])
    end
    for _, item in ipairs(ordered_prefixes) do
      value = replace_prefix(value, item[1], item[2])
    end
    for _, item in ipairs(ordered_embedded_replacements) do
      value = replace_all(value, item[1], item[2])
    end
    return redact_sensitive_values(value)
  end

  local function redact_narrative(value)
    return (value:gsub("[A-Za-z0-9_.%-]+", function(token)
      local last = #token
      while last > 0 and token:byte(last) == 46 do last = last - 1 end
      local word = token:sub(1, last)
      local replacement = module_replacements[word]
      if not replacement and (word:sub(1, 8) == "luaopen_" or word:sub(1, 10) == "luaJIT_BC_") then
        replacement = "<redacted-symbol>"
      end
      if replacement then return replacement .. token:sub(last + 1) end
    end))
  end

  local copies, copied = {}, 0
  local function clone(value, depth, field, narrative)
    copied = copied + 1
    if copied > REDACTION_MAX_NODES or depth > 32 then return nil, false end
    if type_value(value) == "string" then
      if field == "module" and module_replacements[value] ~= nil then
        return module_replacements[value], true
      end
      local clean = redact_string(value)
      if narrative and raw_next(module_replacements) then clean = redact_narrative(clean) end
      return clean, true
    end
    if type_value(value) ~= "table" then return value, true end
    if copies[value] ~= nil then return copies[value], true end
    local result, clean_keys = {}, {}
    copies[value] = result
    for key, child in raw_next, value do
      local text = narrative or key == "evidence" or key == "action" or key == "limits"
        or key == "limitations"
      local clean, ok = clone(child, depth + 1, key, text)
      if not ok then return nil, false end
      local clean_key = type_value(key) == "string" and redact_string(key) or key
      if clean_keys[clean_key] then return nil, false end
      clean_keys[clean_key] = true
      result[clean_key] = clean
    end
    return result, true
  end

  local result, ok = clone(report, 0)
  if not ok then return nil, "report exceeds the redaction input budget" end
  result.redacted = true
  return result
end

local function selected_json(selected, indent, redacted)
  if selected == nil then return "null" end
  local lines = { "{" }
  local has_path = selected.path ~= nil
  lines[#lines + 1] = indent .. '  "stage": ' .. q(selected.stage)
    .. (has_path and "," or "")
  if has_path then
    append_path_fields(lines, indent .. "  ", "path", selected.path, false, redacted)
  end
  lines[#lines + 1] = indent .. "}"
  return table.concat(lines, "\n")
end

local function append_dependency_graph(lines, graph, redacted)
  lines[#lines + 1] = '  "dependency_graph": {'
  lines[#lines + 1] = '    "method": ' .. q(graph.method) .. ","
  lines[#lines + 1] = '    "complete": false,'
  lines[#lines + 1] = '    "truncated": ' .. tostring(graph.truncated) .. ","
  lines[#lines + 1] = '    "depth": ' .. tostring(graph.depth) .. ","
  if graph.limits.child_source_scans ~= nil then
    lines[#lines + 1] = '    "limits": { "nodes": '
      .. tostring(graph.limits.nodes) .. ', "edges": ' .. tostring(graph.limits.edges)
      .. ', "child_source_scans": ' .. tostring(graph.limits.child_source_scans) .. " },"
    lines[#lines + 1] = '    "source_scans": ' .. tostring(graph.source_scans) .. ","
  else
    lines[#lines + 1] = '    "limits": { "nodes": '
      .. tostring(graph.limits.nodes) .. ', "edges": ' .. tostring(graph.limits.edges) .. " },"
  end
  if #graph.nodes == 0 then
    lines[#lines + 1] = '    "nodes": [],'
  else
    lines[#lines + 1] = '    "nodes": ['
    for index, item in ipairs(graph.nodes) do
      local comma = index < #graph.nodes and "," or ""
      lines[#lines + 1] = "      {"
      lines[#lines + 1] = '        "id": ' .. tostring(item.id) .. ","
      lines[#lines + 1] = '        "module": ' .. q(item.module) .. ","
      lines[#lines + 1] = '        "depth": ' .. tostring(item.depth) .. ","
      lines[#lines + 1] = '        "status": ' .. q(item.status) .. ","
      if item.scan_status ~= nil then
        lines[#lines + 1] = '        "scan_status": ' .. q(item.scan_status) .. ","
      end
      lines[#lines + 1] = '        "selected": '
        .. selected_json(item.selected, "        ", redacted)
      lines[#lines + 1] = "      }" .. comma
    end
    lines[#lines + 1] = "    ],"
  end
  if #graph.edges == 0 then
    lines[#lines + 1] = '    "edges": [],'
  else
    lines[#lines + 1] = '    "edges": ['
    for index, edge in ipairs(graph.edges) do
      local comma = index < #graph.edges and "," or ""
      lines[#lines + 1] = "      {"
      lines[#lines + 1] = '        "from": ' .. tostring(edge.from) .. ","
      lines[#lines + 1] = '        "to": '
        .. (edge.to == nil and "null" or tostring(edge.to)) .. ","
      lines[#lines + 1] = '        "module": ' .. q(edge.module) .. ","
      lines[#lines + 1] = '        "line": ' .. tostring(edge.line) .. ","
      lines[#lines + 1] = '        "relation": ' .. q(edge.relation) .. ","
      lines[#lines + 1] = '        "status": ' .. q(edge.status)
      lines[#lines + 1] = "      }" .. comma
    end
    lines[#lines + 1] = "    ],"
  end
  lines[#lines + 1] = '    "limitations": ' .. string_array(graph.limitations)
  lines[#lines + 1] = "  }"
end

function M.json(report)
  local lines = {}
  local findings = sorted_copy(report.findings)
  lines[#lines + 1] = "{"
  lines[#lines + 1] = '  "schema_version": ' .. tostring(report.schema_version) .. ","
  if report.redacted then lines[#lines + 1] = '  "redacted": true,' end
  lines[#lines + 1] = '  "module": ' .. q(report.module) .. ","
  lines[#lines + 1] = '  "runtime": {'
  append_path_fields(lines, "    ", "executable", report.runtime.executable, true, report.redacted)
  lines[#lines + 1] = '    "version": ' .. q(report.runtime.version) .. ","
  lines[#lines + 1] = '    "runtime_name": ' .. q(report.runtime.runtime_name or report.runtime.version) .. ","
  lines[#lines + 1] = '    "family": ' .. q(report.runtime.family or "PUC Lua") .. ","
  lines[#lines + 1] = '    "implementation": ' .. q(report.runtime.implementation or "PUC Lua") .. ","
  lines[#lines + 1] = '    "integer_representation": '
    .. q(report.runtime.integer_representation or "unknown") .. ","
  lines[#lines + 1] = '    "searchers_field": ' .. q(report.runtime.searchers_field or "searchers") .. ","
  lines[#lines + 1] = '    "model": ' .. q(report.runtime.model) .. ","
  lines[#lines + 1] = '    "init_suppressed": '
    .. string_array(report.runtime.init_suppressed or {}) 
  lines[#lines + 1] = "  },"
  lines[#lines + 1] = '  "outcome": ' .. q(report.outcome) .. ","
  if report.selected == nil then
    lines[#lines + 1] = '  "selected": null,'
  else
    lines[#lines + 1] = '  "selected": {'
    lines[#lines + 1] = '    "stage": ' .. q(report.selected.stage)
      .. (report.selected.path ~= nil and "," or "")
    if report.selected.path ~= nil then
      append_path_fields(lines, "    ", "path", report.selected.path, false, report.redacted)
    end
    lines[#lines + 1] = "  },"
  end
  if #report.candidates == 0 then
    lines[#lines + 1] = '  "candidates": [],'
  else
    lines[#lines + 1] = '  "candidates": ['
    for i, candidate in ipairs(report.candidates) do
      local comma = i < #report.candidates and "," or ""
      lines[#lines + 1] = "    {"
      lines[#lines + 1] = '      "stage": ' .. q(candidate.stage) .. ","
      append_path_fields(lines, "      ", "path", candidate.path, true, report.redacted)
      lines[#lines + 1] = '      "state": ' .. q(candidate.state)
      lines[#lines + 1] = "    }" .. comma
    end
    lines[#lines + 1] = "  ],"
  end
  if #findings == 0 then
    lines[#lines + 1] = '  "findings": [],'
  else
    lines[#lines + 1] = '  "findings": ['
    for i, finding in ipairs(findings) do
      local comma = i < #findings and "," or ""
      lines[#lines + 1] = "    {"
      lines[#lines + 1] = '      "code": ' .. q(finding.code) .. ","
      lines[#lines + 1] = '      "confidence": ' .. q(finding.confidence) .. ","
      lines[#lines + 1] = '      "evidence": ' .. q(finding.evidence) .. ","
      lines[#lines + 1] = '      "action": ' .. q(finding.action)
      lines[#lines + 1] = "    }" .. comma
    end
    lines[#lines + 1] = "  ],"
  end
  lines[#lines + 1] = '  "limits": ' .. string_array(report.limits)
    .. ((report.source_analysis ~= nil or report.dependency_graph ~= nil) and "," or "")
  if report.source_analysis ~= nil then
    local analysis = report.source_analysis
    lines[#lines + 1] = '  "source_analysis": {'
    lines[#lines + 1] = '    "status": ' .. q(analysis.status) .. ","
    lines[#lines + 1] = '    "method": ' .. q(analysis.method) .. ","
    lines[#lines + 1] = '    "complete": false,'
    if #analysis.literal_requires == 0 then
      lines[#lines + 1] = '    "literal_requires": [],'
    else
      lines[#lines + 1] = '    "literal_requires": ['
      for index, dependency in ipairs(analysis.literal_requires) do
        local comma = index < #analysis.literal_requires and "," or ""
        lines[#lines + 1] = '      { "module": ' .. q(dependency.module)
          .. ', "line": ' .. tostring(dependency.line) .. " }" .. comma
      end
      lines[#lines + 1] = '    ],'
    end
    lines[#lines + 1] = '    "dynamic_calls": ' .. tostring(analysis.dynamic_calls) .. ","
    lines[#lines + 1] = '    "unsupported_literals": '
      .. tostring(analysis.unsupported_literals) .. ","
    lines[#lines + 1] = '    "truncated": ' .. tostring(analysis.truncated)
      .. (analysis.reason ~= nil and "," or "")
    if analysis.reason ~= nil then
      lines[#lines + 1] = '    "reason": ' .. q(analysis.reason)
    end
    lines[#lines + 1] = "  }" .. (report.dependency_graph ~= nil and "," or "")
  end
  if report.dependency_graph ~= nil then
    append_dependency_graph(lines, report.dependency_graph, report.redacted)
  end
  lines[#lines + 1] = "}"
  return table.concat(lines, "\n") .. "\n"
end

local function display(value)
  return util.to_display(value)
end

local function primary_finding(report)
  if report.primary == nil then
    return report.findings[1], 1
  end
  for i, finding in ipairs(report.findings) do
    if finding.code == report.primary then
      return finding, i
    end
  end
  return report.findings[1], 1
end

local function lead_sentence(report)
  local module = display(report.module)
  local version = display(report.runtime.runtime_name or report.runtime.version)
  local selected = report.selected
  if selected == nil then
    if report.primary == "NO_MATCH" then
      return module .. " has no readable match under " .. version .. "."
    end
    if report.outcome == "uncertain" then
      return "The resolution of " .. module .. " under " .. version
        .. " is uncertain because an earlier candidate could not be inspected."
    end
    return "The resolution of " .. module .. " under " .. version .. " is uncertain."
  end
  if selected.stage == "loaded" then
    return module .. " is already loaded under " .. version
      .. "; require returns the loaded value without a file search."
  end
  if selected.stage == "preload" then
    return module .. " is preloaded under " .. version
      .. "; require would call the registered preload function."
  end
  return module .. " resolves to " .. display(selected.path) .. " under " .. version .. "."
end

function M.text(report)
  local lines = {}
  local primary = primary_finding(report)
  lines[#lines + 1] = lead_sentence(report)
  if primary ~= nil then
    lines[#lines + 1] = display(primary.evidence)
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "Interpreter: " .. display(report.runtime.executable)
  lines[#lines + 1] = "Version: " .. display(report.runtime.version)
  lines[#lines + 1] = "Runtime: " .. display(report.runtime.implementation or report.runtime.family or "PUC Lua")
  lines[#lines + 1] = "Model: fresh stock process"
  if report.redacted then lines[#lines + 1] = "Privacy: redacted paths" end
  local init = report.runtime.init_suppressed or {}
  lines[#lines + 1] = "Init hooks suppressed: "
    .. (#init == 0 and "none" or display(table.concat(init, ", ")))
  lines[#lines + 1] = ""
  lines[#lines + 1] = "Search precedence:"
  lines[#lines + 1] = "  1. package.loaded"
  lines[#lines + 1] = "  2. package.preload"
  lines[#lines + 1] = "  3. package.path (Lua searcher)"
  lines[#lines + 1] = "  4. package.cpath (direct C searcher)"
  lines[#lines + 1] = "  5. package.cpath (all-in-one C searcher)"
  lines[#lines + 1] = ""
  if #report.candidates == 0 then
    lines[#lines + 1] = "Candidates (search order): none"
  else
    lines[#lines + 1] = "Candidates (search order):"
    for i, candidate in ipairs(report.candidates) do
      lines[#lines + 1] = string.format("  %d. [%s] %s (%s)", i,
        display(candidate.stage), display(candidate.path), display(candidate.state))
    end
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "Findings:"
  if primary ~= nil then
    lines[#lines + 1] = "  1. " .. primary.code .. " (" .. primary.confidence .. "): "
      .. display(primary.evidence)
    lines[#lines + 1] = "     Action: " .. display(primary.action)
  end
  local shown = 1
  for i, finding in ipairs(report.findings) do
    if finding ~= primary then
      shown = shown + 1
      lines[#lines + 1] = "  " .. shown .. ". " .. finding.code .. " ("
        .. finding.confidence .. "): " .. display(finding.evidence)
      lines[#lines + 1] = "     Action: " .. display(finding.action)
    end
  end
  if report.source_analysis ~= nil then
    local analysis = report.source_analysis
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Source dependency evidence (incomplete lexical scan):"
    if analysis.status == "partial" then
      if #analysis.literal_requires == 0 then
        lines[#lines + 1] = "  Literal require calls found: none"
      else
        for _, dependency in ipairs(analysis.literal_requires) do
          lines[#lines + 1] = "  line " .. tostring(dependency.line) .. ": require('"
            .. display(dependency.module) .. "')"
        end
      end
      lines[#lines + 1] = "  Dynamic calls: " .. tostring(analysis.dynamic_calls)
      lines[#lines + 1] = "  Unsupported literal names: " .. tostring(analysis.unsupported_literals)
      if analysis.truncated then
        lines[#lines + 1] = "  Scan stopped at its token or result limit"
      end
      lines[#lines + 1] = "  Paths were not resolved; aliases, local shadowing and runtime-computed names are not covered."
    elseif analysis.reason ~= nil then
      lines[#lines + 1] = "  " .. display(analysis.reason)
    else
      lines[#lines + 1] = "  No source file was available to scan."
    end
  end
  if report.dependency_graph ~= nil then
    local graph = report.dependency_graph
    lines[#lines + 1] = ""
    lines[#lines + 1] = graph.source_scans ~= nil
      and ("Recursive dependency graph (incomplete, depth " .. tostring(graph.depth) .. "):")
      or "Direct dependency graph (incomplete):"
    if graph.source_scans ~= nil then
      lines[#lines + 1] = "  Child Lua sources scanned: " .. tostring(graph.source_scans)
    end
    for _, item in ipairs(graph.nodes) do
      local selected = item.selected
      local location = selected and selected.path
        and (" at " .. display(selected.path))
        or (selected and (" via " .. display(selected.stage)) or "")
      local scan_note = item.scan_status ~= nil
        and ("; source scan: " .. display(item.scan_status)) or ""
      lines[#lines + 1] = string.format("  [%d] %s: %s%s%s",
        item.id, display(item.module), display(item.status), location, scan_note)
    end
    for _, edge in ipairs(graph.edges) do
      local target = edge.to and ("[" .. tostring(edge.to) .. "]") or "[not expanded]"
      lines[#lines + 1] = string.format("  [%d] --require('%s') at line %d--> %s (%s, %s)",
        edge.from, display(edge.module), edge.line, target,
        display(edge.status), display(edge.relation))
    end
    if graph.truncated then
      lines[#lines + 1] = "  Graph stopped at a configured resource limit."
    end
    for _, limitation in ipairs(graph.limitations) do
      lines[#lines + 1] = "  Limit: " .. display(limitation)
    end
  end
  if #report.limits > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Limits:"
    for _, limit in ipairs(report.limits) do
      lines[#lines + 1] = "  - " .. display(limit)
    end
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "Preflight note: no module code was executed; 'located' does not show that the module ran."
  lines[#lines + 1] = "Next step: " .. (primary and display(primary.action)
    or "Review the report and rerun the check.")
  return table.concat(lines, "\n") .. "\n"
end

return M
