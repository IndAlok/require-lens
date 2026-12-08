-- Small ELF identification reader and dynamic-symbol adapter.
-- Parsing is deliberately limited to the 20-byte header prefix and the
-- rows of `readelf --wide --dyn-syms`; it does not emulate the linker.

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
  local endian = enc == 1 and "<" or ">"
  local e_type, e_machine = string.unpack(endian .. "I2I2", bytes, 17)
  return {
    kind = "ok", magic = true, class = class, enc = enc,
    ident_version = ident_version, e_type = e_type, e_machine = e_machine,
    endian = endian,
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
function M.parse_dynsyms(result, wanted)
  if result == nil then
    return { ok = false, reason = "readelf was not run" }
  end
  if result.popen_failed then
    return { ok = false, reason = result.error or "readelf could not be started" }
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
  local rows = {}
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
          local bare, version = strip_version(name)
          rows[#rows + 1] = {
            num = tonumber(num), value = value, size = tonumber(size),
            type = typ, bind = bind, vis = vis, ndx = ndx,
            name = bare, version = version,
          }
        else
          return { ok = false, reason = "unparseable readelf symbol row: " .. line }
        end
      end
    end
  end
  if not saw_dynsym or not saw_columns then
    return { ok = false, reason = "readelf output has no usable .dynsym table" }
  end
  if #rows ~= declared then
    return {
      ok = false,
      reason = "readelf declared " .. declared .. " dynamic symbols but "
        .. #rows .. " rows were decoded",
    }
  end

  local kept = {}
  for _, row in ipairs(rows) do
    if wanted[row.name] then
      kept[#kept + 1] = row
    end
  end
  return { ok = true, rows = kept, declared = declared, parsed = #rows }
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
    and row.version == nil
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
  if fallback_status == "ok" then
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
