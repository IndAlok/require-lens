-- Platform boundary for Require Lens. This is the only module that touches
-- the filesystem or starts a subprocess. Every other module receives this
-- adapter by injection, so unit tests can replace it with a fake.

local util = require("util")

local M = {}

local BUDGET = {
  templates_per_stage = 256,
  candidate_path_bytes = 4096,
  native_file_bytes = 64 * 1024 * 1024,
  readelf_output_bytes = 2 * 1024 * 1024,
  stat_output_bytes = 4096,
  header_bytes = 20,
}
M.BUDGET = BUDGET

local function normalize_status(ok, how, code)
  if ok == true then
    return true, 0
  end
  if ok == 0 and (how == nil or how == "exit") then
    return true, 0
  end
  if how == "exit" and type(code) == "number" then
    return false, code
  end
  if type(ok) == "number" then
    return false, ok
  end
  return false, code or 1
end
M._normalize_status = normalize_status

local function split_tool_path(value)
  local dirs = {}
  if value == nil or value == "" then
    return { "/usr/bin", "/bin" }
  end
  for part in (value .. ":"):gmatch("(.-):") do
    if part ~= "" then
      dirs[#dirs + 1] = part
    end
  end
  if #dirs == 0 then
    return { "/usr/bin", "/bin" }
  end
  return dirs
end
M.split_tool_path = split_tool_path

local function lower(s)
  return s:lower()
end

local function err_is(err, text)
  return err ~= nil and lower(tostring(err)):find(text, 1, true) ~= nil
end

local function open_error_kind(err)
  if err_is(err, "permission denied") then
    return "permission"
  end
  if err_is(err, "no such file") or err_is(err, "not a directory")
    or err_is(err, "too many levels") or err_is(err, "file name too long")
    or err_is(err, "no such file or directory") then
    return "absent"
  end
  return "other"
end
M._open_error_kind = open_error_kind

local Adapter = {}
Adapter.__index = Adapter

function M.new(opts)
  opts = opts or {}
  local self = setmetatable({}, Adapter)
  self.io_open = opts.open or io.open
  self.io_popen = opts.popen or io.popen
  self.getenv = opts.getenv or os.getenv
  self.tool_dirs = opts.tool_dirs or split_tool_path(self.getenv("REQUIRE_LENS_TOOL_PATH"))
  self.stat_path = nil
  self.readelf_path = nil
  self.calls = {}
  self.opens = {}
  self.probed = false
  self.popen_failed = false
  return self
end

-- Run one fixed command, capturing at most budget+1 bytes. Returns a record.
function Adapter:_run(command, budget)
  self.calls[#self.calls + 1] = command
  if self.io_popen == nil then
    return { ok = false, output = "", status = nil, popen_failed = true,
             error = "io.popen is unavailable (interpreter built without POSIX support)" }
  end
  local ok, pipe = pcall(self.io_popen, command, "r")
  if not ok or pipe == nil then
    return { ok = false, output = "", status = nil, popen_failed = true,
             error = "io.popen failed (interpreter must be built with POSIX support)" }
  end
  local data = pipe:read(budget + 1)
  if data == nil then
    data = ""
  end
  local close_ok, how, code = pipe:close()
  local exited_ok, status = normalize_status(close_ok, how, code)
  if #data > budget then
    return { ok = false, output = "", status = status, truncated = true,
             error = "captured output exceeded the " .. budget .. " byte budget" }
  end
  return { ok = exited_ok, output = data, status = status, truncated = false }
end
M.Adapter = Adapter

function Adapter:_probe_one(name, wanted)
  for _, dir in ipairs(self.tool_dirs) do
    local candidate = dir .. "/" .. name
    local command = "LC_ALL=C " .. util.shellquote(candidate) .. " --version 2>&1"
    local result = self:_run(command, 65536)
    if result.popen_failed then
      self.popen_failed = true
      return nil
    end
    if result.ok and not result.truncated then
      local first = result.output:match("^([^\n]*)") or ""
      if lower(first):find(wanted, 1, true) then
        return candidate
      end
    end
  end
  return nil
end

function Adapter:probe_tools()
  if self.probed then
    return true
  end
  local stat_path = self:_probe_one("stat", "gnu coreutils")
  if stat_path == nil then
    if self.popen_failed then
      return nil, {
        popen = true,
        message = "io.popen is unavailable; the interpreter must be built with "
          .. "POSIX support so Require Lens can run GNU stat and readelf",
      }
    end
    return nil, {
      tool = "stat", dirs = self.tool_dirs,
      message = "GNU stat (GNU coreutils) not found or not executable",
      package = "GNU coreutils",
    }
  end
  local readelf_path = self:_probe_one("readelf", "gnu")
  if readelf_path == nil or not lower(readelf_path):find("readelf", 1, true) then
    return nil, {
      tool = "readelf", dirs = self.tool_dirs,
      message = "GNU readelf (GNU binutils) not found or not executable",
      package = "GNU binutils",
    }
  end
  -- The readelf identity check must be about the program, not just its name.
  local verify = self:_run("LC_ALL=C " .. util.shellquote(readelf_path) .. " --version 2>&1", 65536)
  if not verify.ok or not lower(verify.output):find("readelf", 1, true) then
    return nil, {
      tool = "readelf", dirs = self.tool_dirs,
      message = "GNU readelf (GNU binutils) not found or not executable",
      package = "GNU binutils",
    }
  end
  self.stat_path = stat_path
  self.readelf_path = readelf_path
  self.probed = true
  return true
end

local FILE_TYPES = {
  [0x1] = "fifo",
  [0x2] = "chardev",
  [0x4] = "dir",
  [0x6] = "blockdev",
  [0x8] = "regular",
  [0xA] = "symlink",
  [0xC] = "socket",
}

local function parse_stat_output(output)
  local mode_hex, size = output:match("^(%x+)%s+(%d+)\n?$")
  if mode_hex == nil then
    return nil
  end
  local mode = tonumber(mode_hex, 16)
  if mode == nil then
    return nil
  end
  local kind = FILE_TYPES[math.floor(mode / 4096) % 16]
  if kind == nil then
    kind = "unknown"
  end
  return kind, tonumber(size)
end
M._parse_stat_output = parse_stat_output

local function permission_limit(path)
  return "Candidate '" .. path .. "' could not be inspected (permission denied); "
    .. "a process with different permissions could select a file at this path."
end

local function special_limit(path, kind)
  return "Candidate '" .. path .. "' is a " .. kind
    .. ", not a regular file; it was not opened and could not be classified."
end

function Adapter:classify(path)
  self.calls[#self.calls + 1] = "classify " .. path
  if path == "" then
    return { kind = "missing", blocks = false, size = nil, empty_template = true }
  end
  if #path > BUDGET.candidate_path_bytes then
    return {
      kind = "uninspected", blocks = false, size = nil,
      limit = "Candidate path is " .. #path .. " bytes, over the "
        .. BUDGET.candidate_path_bytes .. " byte budget; Linux cannot open it.",
    }
  end
  if not self.probed then
    local ok, err = self:probe_tools()
    if not ok then
      return { kind = "toolerror", blocks = true, tool_error = err, limit = err.message }
    end
  end
  local command = "LC_ALL=C " .. util.shellquote(self.stat_path)
    .. " -L -c '%f %s' -- " .. util.shellquote(path) .. " 2>&1"
  local result = self:_run(command, BUDGET.stat_output_bytes)
  if result.popen_failed then
    return { kind = "toolerror", blocks = true, popen_failed = true,
             limit = result.error, error = result.error }
  end
  if result.truncated then
    return {
      kind = "uninspected", blocks = true, size = nil,
      limit = "stat output for candidate '" .. path .. "' exceeded the "
        .. BUDGET.stat_output_bytes .. " byte budget.",
    }
  end

  local function probe_open()
    local handle, err = self.io_open(path, "r")
    self.opens[#self.opens + 1] = { path = path, err = err and tostring(err) or nil, ok = handle ~= nil }
    if handle ~= nil then
      handle:close()
      return true, nil
    end
    return false, tostring(err)
  end

  if result.ok then
    local kind, size = parse_stat_output(result.output)
    if kind == nil then
      return {
        kind = "uninspected", blocks = true, size = nil,
        limit = "stat output for candidate '" .. path .. "' could not be parsed.",
      }
    end
    if kind == "fifo" or kind == "socket" or kind == "chardev" or kind == "blockdev" then
      return { kind = kind, blocks = true, size = size, limit = special_limit(path, kind) }
    end
    if kind ~= "regular" and kind ~= "dir" then
      return {
        kind = "uninspected", blocks = true, size = size,
        limit = special_limit(path, kind),
      }
    end
    local opened, open_err = probe_open()
    if opened then
      return { kind = kind, blocks = false, size = size, readable = true }
    end
    if open_error_kind(open_err) == "permission" then
      return { kind = "unreadable", blocks = true, size = size, limit = permission_limit(path) }
    end
    return {
      kind = "uninspected", blocks = true, size = size,
      limit = "Candidate '" .. path .. "' changed between stat and open: " .. open_err,
    }
  end

  -- Never open a path whose type stat could not establish.
  local reason = result.output:match(".*: ([^\n]+)\n?$")
  local kind = open_error_kind(reason)
  if kind == "permission" then
    return { kind = "unreadable", blocks = true, limit = permission_limit(path) }
  end
  if kind == "absent" then return { kind = "missing", blocks = false } end
  return { kind = "uninspected", blocks = true,
    limit = "GNU stat could not classify candidate '" .. path .. "'." }

end

function Adapter:read_header(path)
  local data, err = util.readfile_bytes(self.io_open, path, BUDGET.header_bytes, "rb")
  self.opens[#self.opens + 1] = { path = path, header = true, ok = data ~= nil }
  if data == nil then
    return nil, tostring(err)
  end
  return data
end

function Adapter:read_self_header()
  -- Read from the running interpreter itself, not from a child process.
  return self:read_header("/proc/self/exe")
end

function Adapter:self_pid()
  local handle, err = self.io_open("/proc/self/stat", "r")
  if handle == nil then
    return nil, tostring(err)
  end
  local data = handle:read(4096)
  handle:close()
  if data == nil then
    return nil, "empty /proc/self/stat"
  end
  local pid = data:match("^(%d+)")
  if pid == nil then
    return nil, "unparseable /proc/self/stat"
  end
  return pid
end

function Adapter:stat_identity(path)
  if not self.probed then
    local ok, err = self:probe_tools()
    if not ok then
      return nil, err.message
    end
  end
  local command = "LC_ALL=C " .. util.shellquote(self.stat_path)
    .. " -L -c '%d %i' -- " .. util.shellquote(path) .. " 2>&1"
  local result = self:_run(command, BUDGET.stat_output_bytes)
  if not result.ok then
    return nil, result.error or result.output
  end
  local dev, ino = result.output:match("^(%d+)%s+(%d+)\n?$")
  if dev == nil then
    return nil, "unparseable stat identity for " .. path
  end
  return { dev = dev, ino = ino }
end

function Adapter:readelf_dynsyms(path)
  if not self.probed then
    local ok, err = self:probe_tools()
    if not ok then
      return { ok = false, tool_error = err, output = "", status = nil, truncated = false }
    end
  end
  local command = "LC_ALL=C " .. util.shellquote(self.readelf_path)
    .. " --wide --dyn-syms -- " .. util.shellquote(path) .. " 2>&1"
  local result = self:_run(command, BUDGET.readelf_output_bytes)
  result.path = path
  return result
end

return M
