-- Deterministic text and JSON renderers. Both consume one Report record.

local util = require("util")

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

local function append_path_fields(lines, indent, key, value, comma)
  local encoded, invalid = q_with_invalid(value)
  lines[#lines + 1] = indent .. '"' .. key .. '": ' .. encoded
    .. (invalid and (",\n" .. indent .. '"' .. key .. '_hex": "' .. util.hex(value) .. '"') or "")
    .. (comma and "," or "")
end

function M.json(report)
  local lines = {}
  local findings = sorted_copy(report.findings)
  lines[#lines + 1] = "{"
  lines[#lines + 1] = '  "schema_version": ' .. tostring(report.schema_version) .. ","
  lines[#lines + 1] = '  "module": ' .. q(report.module) .. ","
  lines[#lines + 1] = '  "runtime": {'
  append_path_fields(lines, "    ", "executable", report.runtime.executable, true)
  lines[#lines + 1] = '    "version": ' .. q(report.runtime.version) .. ","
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
      append_path_fields(lines, "    ", "path", report.selected.path, false)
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
      append_path_fields(lines, "      ", "path", candidate.path, true)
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
  local version = display(report.runtime.version)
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
  lines[#lines + 1] = "Model: fresh stock process"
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
