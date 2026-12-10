-- Small ELF identification, dynamic-symbol, and dependency metadata adapter.
-- It does not emulate the platform dynamic linker.

local M = {}

local ET_DYN = 3
local EM_X86_64 = 62
M.ET_DYN = ET_DYN
M.EM_X86_64 = EM_X86_64

local TYPE_NAMES = {
  [0] = "ET_NONE", [1] = "ET_REL", [2] = "ET_EXEC", [3] = "ET_DYN", [4] = "ET_CORE",
}
local MACHINE_NAMES = {
  [3] = "EM_386", [8] = "EM_MIPS", [20] = "EM_PPC", [21] = "EM_PPC64",
  [40] = "EM_ARM", [62] = "EM_X86_64", [183] = "EM_AARCH64",
  [243] = "EM_RISCV", [247] = "EM_BPF",
}
M.TYPE_NAMES = TYPE_NAMES
M.MACHINE_NAMES = MACHINE_NAMES

local function class_name(class)
  if class == 1 then return "ELF32" end
  if class == 2 then return "ELF64" end
  return tostring(class)
end
M.class_name = class_name

local function enc_name(enc)
  if enc == 1 then return "little-endian" end
  if enc == 2 then return "big-endian" end
  return tostring(enc)
end
M.enc_name = enc_name

local function type_name(value)
  return TYPE_NAMES[value] or ("type " .. tostring(value))
end
M.type_name = type_name

local function machine_name(value)
  return MACHINE_NAMES[value] or ("machine " .. tostring(value))
end
M.machine_name = machine_name

function M.identify(bytes)
  if bytes == nil or #bytes < 4 or bytes:sub(1, 4) ~= "\127ELF" then
    return { kind = "not_elf", magic = false }
  end
  if #bytes < 20 then
    return {
      kind = "malformed", magic = true,
      reason = "only " .. #bytes .. " header bytes are present (20 are needed)",
    }
  end
  local class = bytes:byte(5)
  local enc = bytes:byte(6)
  local ident_version = bytes:byte(7)
  if class ~= 1 and class ~= 2 then
    return {
      kind = "malformed", magic = true,
      reason = "unknown ELF class byte " .. tostring(class),
    }
  end
  if enc ~= 1 and enc ~= 2 then
    return {
      kind = "malformed", magic = true,
      reason = "unknown ELF data-encoding byte " .. tostring(enc),
    }
  end
  if ident_version ~= 1 then
    return {
      kind = "malformed", magic = true,
      reason = "ELF identification version " .. tostring(ident_version) .. " (1 expected)",
    }
  end
  local function read_u16(offset)
    local first, second = bytes:byte(offset, offset + 1)
    if enc == 1 then
      return first + second * 256
    end
    return first * 256 + second
  end
  local e_type, e_machine = read_u16(17), read_u16(19)
  return {
    kind = "ok", magic = true, class = class, enc = enc,
    ident_version = ident_version, e_type = e_type, e_machine = e_machine,
    endian = enc == 1 and "<" or ">",
  }
end

function M.compare_identity(candidate, self_id)
  if candidate == nil or candidate.kind ~= "ok" then
    return nil, "candidate header is not readable"
  end
  if self_id == nil or self_id.kind ~= "ok" then
    return nil, "running interpreter header is not readable"
  end
  local differences = {}
  if candidate.class ~= self_id.class then
    differences[#differences + 1] = {
      field = "class", candidate = class_name(candidate.class), self = class_name(self_id.class),
    }
  end
  if candidate.enc ~= self_id.enc then
    differences[#differences + 1] = {
      field = "byte order", candidate = enc_name(candidate.enc), self = enc_name(self_id.enc),
    }
  end
  if candidate.e_machine ~= self_id.e_machine then
    differences[#differences + 1] = {
      field = "machine", candidate = machine_name(candidate.e_machine),
      self = machine_name(self_id.e_machine),
    }
  end
  return {
    matches = #differences == 0,
    differences = differences,
    is_dyn = candidate.e_type == ET_DYN,
    e_type = candidate.e_type,
    e_machine = candidate.e_machine,
  }
end

local function strip_version(name)
  local at = name:find("@", 1, true)
  if at ~= nil then
    return name:sub(1, at - 1), name:sub(at)
  end
  return name, nil
end
M.strip_version = strip_version

local ROW_PATTERN = "^%s*(%d+):%s+(%x+)%s+(%d+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s*(.*)$"

local function looks_like_error(line)
  local l = line:lower()
  if l:find("^readelf:%s*error") or l:find("^readelf:%s*warning") then
    return true
  end
  if l:find("^error:") or l:find("^warning:") then
    return true
  end
  return false
end
M._looks_like_error = looks_like_error

-- Parse captured `readelf --wide --dyn-syms` output. `wanted` is a set of
-- bare symbol names to retain; `declared` counts are checked explicitly.
function M.parse_dynsyms(result, wanted, import_limit)
  if result == nil then
    return { ok = false, reason = "readelf was not run" }
  end
  if result.popen_failed then
    return { ok = false, reason = result.error or "readelf could not be started" }
  end
  if result.tool_error ~= nil then
    return { ok = false, reason = result.tool_error.message
      or "GNU readelf is unavailable for native symbol inspection" }
  end
  if result.timed_out then
    return { ok = false, reason = result.error or "readelf exceeded its command timeout" }
  end
  if result.truncated then
    return { ok = false, reason = result.error or "readelf output exceeded the capture budget" }
  end
  local output = result.output or ""
  if not result.ok then
    local first = output:match("^([^\n]*)") or ""
    return { ok = false, reason = "readelf exited with status "
      .. tostring(result.status) .. (first ~= "" and (": " .. first) or "") }
  end
  local saw_error = false
  for line in (output .. "\n"):gmatch("(.-)\n") do
    if looks_like_error(line) then
      saw_error = true
    end
  end
  if saw_error then
    return { ok = false, reason = "readelf reported an error or warning" }
  end

  local declared = 0
  local saw_dynsym = false
  local saw_columns = false
  local rows, parsed, imports, limited = {}, 0, 0, false
  local in_rows = false
  for line in (output .. "\n"):gmatch("(.-)\n") do
    local count = line:match("^Symbol table '%.dynsym' contains (%d+) entries:")
    if count ~= nil then
      declared = declared + tonumber(count)
      saw_dynsym = true
      in_rows = false
    elseif line:match("^%s*Num:%s+Value%s+Size%s+Type%s+Bind%s+Vis%s+Ndx%s+Name%s*$") then
      saw_columns = true
      in_rows = true
    elseif in_rows then
      if line:match("^%s*$") then
        in_rows = false
      else
        local num, value, size, typ, bind, vis, ndx, name = line:match(ROW_PATTERN)
        if num ~= nil then
          parsed = parsed + 1
          local bare, version = strip_version(name)
          if version then version = version:gsub(" %(%d+%)$", "") end
          local keep = wanted[bare]
          if not keep and import_limit and ndx == "UND" and bind == "GLOBAL" and bare ~= "" then
            if imports < import_limit then imports = imports + 1; keep = true
            else limited = true end
          end
          if keep and (#bare > 1024 or (version and #version > 256) or #rows >= 1024) then
            return { ok = false, reason = "dynamic symbol evidence exceeded its budget" }
          end
          if keep then rows[#rows + 1] = {
            num = tonumber(num), value = value, size = tonumber(size),
            type = typ, bind = bind, vis = vis, ndx = ndx,
            name = bare, version = version,
          } end
        else
          return { ok = false, reason = "unparseable readelf symbol row: " .. line }
        end
      end
    end
  end
  if not saw_dynsym or not saw_columns then
    return { ok = false, reason = "readelf output has no usable .dynsym table" }
  end
  if parsed ~= declared then
    return {
      ok = false,
      reason = "readelf declared " .. declared .. " dynamic symbols but "
        .. parsed .. " rows were decoded",
    }
  end

  return { ok = true, rows = rows, declared = declared, parsed = parsed, limited = limited }
end

local DYNAMIC_LINE_LIMIT = 8192
local DYNAMIC_TAG_LIMIT = 4096
local DYNAMIC_NEEDED_LIMIT = 64
local DYNAMIC_PATH_LIMIT = 16
local DYNAMIC_STRING_LIMIT = 4096
local DYNAMIC_TEXT_LIMIT = 65536

local DYNAMIC_REASON_LIMIT = 512
local raw_get = rawget

local function dynamic_reason(value, fallback)
  if type(value) ~= "string" then return fallback end
  if #value > DYNAMIC_REASON_LIMIT then
    return value:sub(1, DYNAMIC_REASON_LIMIT) .. "..."
  end
  return value
end

local function dynamic_error(result, fallback)
  if type(result) ~= "table" then return "readelf result is not a record" end
  if raw_get(result, "popen_failed") then
    return dynamic_reason(raw_get(result, "error"), "readelf could not be started")
  end
  local tool_error = raw_get(result, "tool_error")
  if tool_error ~= nil then
    if type(tool_error) == "table" then
      return dynamic_reason(raw_get(tool_error, "message"), "GNU readelf is unavailable")
    end
    return "GNU readelf is unavailable"
  end
  if raw_get(result, "timed_out") then
    return dynamic_reason(raw_get(result, "error"), "readelf exceeded its command timeout")
  end
  if raw_get(result, "truncated") then
    return dynamic_reason(raw_get(result, "error"), "readelf output exceeded the capture budget")
  end
  if raw_get(result, "ok") ~= true then
    local raw_output = raw_get(result, "output")
    local output = type(raw_output) == "string" and raw_output or ""
    local first = dynamic_reason(output:match("^([^\n]*)"), "")
    local raw_status = raw_get(result, "status")
    local status = type(raw_status) == "number" and tostring(raw_status) or "unknown"
    return "readelf exited with status " .. status .. (first ~= "" and (": " .. first) or "")
  end
  if type(raw_get(result, "output")) ~= "string" then
    return "readelf output is not a string"
  end
  return fallback
end

local function dynamic_string(value, prefix, allow_empty)
  local contents = value:match("^" .. prefix .. "%s*%[(.*)%]%s*$")
  if contents == nil or (#contents == 0 and not allow_empty) then return nil end
  if #contents > DYNAMIC_STRING_LIMIT or contents:find("[%z\1-\31\127]") then return nil end
  return contents
end

local function add_dynamic_value(list, value, limit, budget)
  if value == nil then return false end
  if #list >= limit or budget.bytes + #value > DYNAMIC_TEXT_LIMIT then
    return false
  end
  list[#list + 1] = value
  budget.bytes = budget.bytes + #value
  return true
end

-- Parse only direct dependency declarations and embedded ELF search-path tags.
-- These values do not establish which objects the runtime loader will select.
function M.parse_dynamic(result)
  if result == nil then return { ok = false, reason = "readelf was not run" } end
  local error_text = dynamic_error(result)
  if error_text ~= nil then return { ok = false, reason = error_text } end

  local output = raw_get(result, "output")
  local report = {
    ok = true, has_dynamic = false, needed = {}, soname = nil,
    rpath = {}, runpath = {}, nodeflib = false,
  }
  local saw_no_dynamic, saw_dynamic_section = false, false
  local declared_entries = 0
  local row_count, line_count = 0, 0
  local string_budget = { bytes = 0 }
  for line in (output .. "\n"):gmatch("(.-)\n") do
    line_count = line_count + 1
    if line_count > DYNAMIC_LINE_LIMIT then
      return { ok = false, reason = "readelf dynamic output exceeded the line limit" }
    end
    if looks_like_error(line) then
      return { ok = false, reason = "readelf reported an error or warning" }
    end
    if line:find("There is no dynamic section in this file", 1, true) then
      saw_no_dynamic = true
    end
    if line:match("^Dynamic section at ") then
      saw_dynamic_section = true
      report.has_dynamic = true
      local declared = line:match(" contains (%d+) entries:%s*$")
      if declared == nil then
        return { ok = false, reason = "unparseable readelf dynamic-section header" }
      end
      declared = tonumber(declared)
      if declared == nil or declared > DYNAMIC_TAG_LIMIT - declared_entries then
        return { ok = false, reason = "readelf dynamic tags exceeded the count limit" }
      end
      declared_entries = declared_entries + declared
    end

    local tag, value = line:match("^%s*0x%x+%s+%(([^%)]+)%)%s*(.-)%s*$")
    if tag ~= nil then
      row_count = row_count + 1
      if row_count > DYNAMIC_TAG_LIMIT then
        return { ok = false, reason = "readelf dynamic section exceeded the row limit" }
      end
      report.has_dynamic = true
      if tag == "NEEDED" then
        local name = dynamic_string(value, "Shared library:")
        if name == nil then
          return { ok = false, reason = "unparseable or oversized DT_NEEDED entry" }
        end
        if not add_dynamic_value(report.needed, name, DYNAMIC_NEEDED_LIMIT, string_budget) then
          return { ok = false, reason = "DT_NEEDED entries exceeded their count or byte limit" }
        end
        report.has_dynamic = true
      elseif tag == "SONAME" then
        local name = dynamic_string(value, "Library soname:")
        if name == nil then return { ok = false, reason = "unparseable or oversized DT_SONAME" } end
        if report.soname ~= nil and report.soname ~= name then
          return { ok = false, reason = "conflicting DT_SONAME entries" }
        end
        report.soname = name
        string_budget.bytes = string_budget.bytes + #name
        if string_budget.bytes > DYNAMIC_TEXT_LIMIT then
          return { ok = false, reason = "dynamic string data exceeded the byte limit" }
        end
        report.has_dynamic = true
      elseif tag == "RPATH" or tag == "RUNPATH" then
        local label = tag == "RPATH" and "Library rpath:" or "Library runpath:"
        local path = dynamic_string(value, label, true)
        if path == nil then return { ok = false, reason = "unparseable or oversized " .. tag } end
        local list = tag == "RPATH" and report.rpath or report.runpath
        if not add_dynamic_value(list, path, DYNAMIC_PATH_LIMIT, string_budget) then
          return { ok = false, reason = tag .. " entries exceeded their count or byte limit" }
        end
        report.has_dynamic = true
      elseif tag == "FLAGS_1" then
        local flags = value:match("^Flags:%s*(.-)%s*$")
        if flags == nil then return { ok = false, reason = "unparseable DT_FLAGS_1 entry" } end
        if (" " .. flags .. " "):find(" NODEFLIB ", 1, true) then report.nodeflib = true end
        report.has_dynamic = true
      end
    end
  end
  if row_count > 0 and not saw_dynamic_section then
    return { ok = false, reason = "readelf dynamic tags have no section header" }
  end
  if saw_dynamic_section and row_count ~= declared_entries then
    return { ok = false, reason = "readelf declared " .. declared_entries
      .. " dynamic tags but " .. row_count .. " rows were decoded" }
  end
  if row_count == 0 and not saw_no_dynamic and not saw_dynamic_section then
    return { ok = false, reason = "readelf output has no recognizable dynamic section" }
  end
  if saw_no_dynamic and report.has_dynamic then
    return { ok = false, reason = "readelf output mixes dynamic tags with a no-section notice" }
  end
  return report
end

local EMBEDDED_DIRECTORY_LIMIT = 16
local EMBEDDED_DEPENDENCY_LIMIT = 16
local EMBEDDED_CANDIDATE_LIMIT = 16

local function replace_origin_tokens(value, origin)
  local output = {}
  local index = 1
  while index <= #value do
    local dollar = value:find("$", index, true)
    if dollar == nil then
      output[#output + 1] = value:sub(index)
      break
    end
    output[#output + 1] = value:sub(index, dollar - 1)
    local token_start = dollar + 1
    local token_end
    local name
    if value:sub(token_start, token_start) == "{" then
      token_start = token_start + 1
      token_end = value:find("}", token_start, true)
      if token_end == nil then return nil, "unterminated dynamic token" end
      name = value:sub(token_start, token_end - 1)
      index = token_end + 1
    else
      token_end = token_start
      while token_end <= #value do
        local byte = value:byte(token_end)
        if not ((byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)
            or (byte >= 48 and byte <= 57) or byte == 95) then
          break
        end
        token_end = token_end + 1
      end
      if token_end == token_start then return nil, "unrecognized dollar token" end
      name = value:sub(token_start, token_end - 1)
      index = token_end
    end
    if name ~= "ORIGIN" then
      return nil, "unsupported dynamic token $" .. name
    end
    if origin == nil then return nil, "$ORIGIN cannot be expanded for a relative object path" end
    output[#output + 1] = origin
  end
  local expanded = table.concat(output)
  if #expanded > DYNAMIC_STRING_LIMIT then return nil, "expanded path exceeds the byte limit" end
  return expanded
end

M.expand_origin = replace_origin_tokens

local function absolute_directory(path)
  if type(path) ~= "string" or path:sub(1, 1) ~= "/" then return nil end
  local directory = path:match("^(.*)/[^/]*$")
  if directory == "" then return "/" end
  return directory
end

M.absolute_directory = absolute_directory

local function split_path_list(value)
  local parts = {}
  local start = 1
  while true do
    local separator = value:find(":", start, true)
    if separator == nil then
      parts[#parts + 1] = value:sub(start)
      return parts
    end
    parts[#parts + 1] = value:sub(start, separator - 1)
    start = separator + 1
  end
end

-- Enumerate only candidates from the object's active embedded path tags.
-- This deliberately does not model environment, cache, default, or libc paths.
function M.embedded_dependency_candidates(dynamic, object_path)
  if type(dynamic) ~= "table" or dynamic.ok ~= true then
    return { ok = false, reason = "ELF dynamic metadata is unavailable" }
  end
  local origin = absolute_directory(object_path)
  local active_paths, search_tag = {}, "none"
  if #dynamic.runpath > 0 then
    active_paths, search_tag = dynamic.runpath, "DT_RUNPATH"
  elseif #dynamic.rpath > 0 then
    active_paths, search_tag = dynamic.rpath, "DT_RPATH"
  end

  local result = {
    ok = true, search_tag = search_tag, dependencies = {}, limitations = {},
    truncated = false,
  }
  local function limitation(message)
    if #result.limitations < 12 then result.limitations[#result.limitations + 1] = message end
  end

  local raw_paths = active_paths
  if #active_paths > 1 then
    raw_paths = {}
    limitation("multiple " .. search_tag .. " tags were present; the active entry is not established")
  end

  local directories, directory_seen = {}, {}
  for _, raw_path in ipairs(raw_paths) do
    if raw_path == "" then
      limitation("an empty embedded path tag was omitted; loader-specific behavior is not modeled")
    else
      for _, raw_directory in ipairs(split_path_list(raw_path)) do
        if #directories >= EMBEDDED_DIRECTORY_LIMIT then
          result.truncated = true
          limitation("embedded path directory limit reached")
          break
        end
        if raw_directory == "" then
          limitation("an empty embedded path component depends on the process working directory")
        else
          local expanded, reason = replace_origin_tokens(raw_directory, origin)
          if expanded == nil then
            limitation(reason)
          elseif expanded:sub(1, 1) ~= "/" then
            limitation("relative embedded paths depend on the process working directory")
          elseif not directory_seen[expanded] then
            directory_seen[expanded] = true
            directories[#directories + 1] = expanded
          end
        end
      end
    end
    if result.truncated then break end
  end

  local candidate_count = 0
  for index, name in ipairs(dynamic.needed) do
    if index > EMBEDDED_DEPENDENCY_LIMIT or candidate_count >= EMBEDDED_CANDIDATE_LIMIT then
      result.truncated = true
      limitation(index > EMBEDDED_DEPENDENCY_LIMIT
        and "DT_NEEDED analysis limit reached" or "embedded provider candidate limit reached")
      break
    end
    local dependency = { name = name, candidate_paths = {}, reason = nil }
    result.dependencies[#result.dependencies + 1] = dependency
    if name:find("/", 1, true) or name:find("$", 1, true) then
      local expanded, reason = replace_origin_tokens(name, origin)
      if expanded == nil then
        dependency.reason = reason
      elseif expanded:sub(1, 1) ~= "/" then
        dependency.reason = "relative DT_NEEDED paths depend on the process working directory"
      else
        dependency.candidate_paths[1] = expanded
        candidate_count = candidate_count + 1
      end
    else
      for _, directory in ipairs(directories) do
        if candidate_count >= EMBEDDED_CANDIDATE_LIMIT then
          result.truncated = true
          limitation("embedded provider candidate limit reached")
          break
        end
        local candidate = directory == "/" and ("/" .. name) or (directory .. "/" .. name)
        if #candidate > DYNAMIC_STRING_LIMIT then
          limitation("an embedded provider candidate exceeded the path byte limit")
        else
          dependency.candidate_paths[#dependency.candidate_paths + 1] = candidate
          candidate_count = candidate_count + 1
        end
      end
      if #directories == 0 and dependency.reason == nil then
        dependency.reason = "no absolute embedded search directory was available"
      end
    end
    if result.truncated then break end
  end
  return result
end

function M.is_defined(row)
  return row.ndx ~= "UND"
end

function M.is_strong_undefined_import(row)
  return row.ndx == "UND" and row.bind == "GLOBAL"
end

function M.is_public_entry(row)
  return M.is_defined(row)
    and (row.bind == "GLOBAL" or row.bind == "WEAK")
    and row.type == "FUNC"
    and (row.vis == "DEFAULT" or row.vis == "PROTECTED")
    and (row.version == nil or row.version:sub(1, 2) == "@@")
end

function M.classify_symbol(row)
  if not M.is_defined(row) then
    return "undefined"
  end
  if M.is_public_entry(row) then
    return "ok_entry"
  end
  return "unusual_entry"
end

local function entry_status(rows, name)
  if name == nil then
    return "absent"
  end
  local best = "absent"
  for _, row in ipairs(rows) do
    if row.name == name then
      local status = M.classify_symbol(row)
      if status == "ok_entry" then
        return "ok"
      elseif status == "unusual_entry" then
        best = "unusual"
      elseif best ~= "unusual" then
        best = "undefined"
      end
    end
  end
  return best
end
M.entry_status = entry_status

function M.find_entry(rows, primary, fallback)
  local primary_status = entry_status(rows, primary)
  local fallback_status = fallback and entry_status(rows, fallback) or "absent"
  if primary_status == "ok" then
    return { status = "ok", entry = primary, primary_status = primary_status,
             fallback_status = fallback_status }
  end
  if fallback_status == "ok" and primary_status ~= "unusual" then
    return { status = "ok", entry = fallback, primary_status = primary_status,
             fallback_status = fallback_status }
  end
  local entry = primary
  local status = primary_status
  if status == "absent" and fallback ~= nil and fallback_status ~= "absent" then
    entry = fallback
    status = fallback_status
  end
  return { status = status, entry = entry, primary_status = primary_status,
           fallback_status = fallback_status }
end

return M
