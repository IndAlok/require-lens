-- Platform boundary for Require Lens. This is the only module that touches
-- the filesystem or starts a subprocess. Every other module receives this
-- adapter by injection, so unit tests can replace it with a fake.

local util = require("util")
local bytecode = require("bytecode")
local source = require("source")

local M = {}

local BUDGET = {
  templates_per_stage = 256,
  candidate_path_bytes = 4096,
  native_file_bytes = 64 * 1024 * 1024,
  readelf_output_bytes = 2 * 1024 * 1024,
  stat_output_bytes = 4096,
  header_bytes = 20,
  bytecode_prefix_bytes = bytecode.PREFIX_BYTES,
  source_bytes = source.MAX_BYTES,
  source_timeout_seconds = source.TIMEOUT_SECONDS,
  header_capture_bytes = 4096,
  access_timeout_seconds = 2,
  header_timeout_seconds = 3,
  tool_timeout_seconds = 10,
  tool_kill_grace_seconds = 1,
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
  local timeout_seconds = opts.timeout_seconds
  if type(timeout_seconds) ~= "number" or timeout_seconds < 1
    or timeout_seconds > 60 or timeout_seconds ~= math.floor(timeout_seconds) then
    timeout_seconds = BUDGET.tool_timeout_seconds
  end
  self.io_open = opts.open or io.open
  self.io_popen = opts.popen or io.popen
  self.getenv = opts.getenv or os.getenv
  self.tool_dirs = opts.tool_dirs or split_tool_path(self.getenv("REQUIRE_LENS_TOOL_PATH"))
  self.stat_path = nil
  self.head_path = nil
  self.head_error = nil
  self.readelf_path = nil
  self.readelf_error = nil
  self.timeout_path = opts.timeout_path
  self.source_probe_path = opts.source_probe_path
  self.timeout_seconds = timeout_seconds
  self.calls = {}
  self.opens = {}
  self.probed = false
  self.popen_failed = false
  self.command_timed_out = nil
  return self
end

-- Run one fixed command, capturing at most budget+1 bytes. Returns a record.
function Adapter:_run(command, budget, timeout_seconds)
  self.calls[#self.calls + 1] = command
  if self.io_popen == nil then
    return { ok = false, output = "", status = nil, popen_failed = true,
             error = "io.popen is unavailable (interpreter built without POSIX support)" }
  end
  local bounded_command = command
  timeout_seconds = timeout_seconds or self.timeout_seconds
  if self.timeout_path ~= nil then
    bounded_command = "LC_ALL=C " .. util.shellquote(self.timeout_path)
      .. " --verbose --kill-after=" .. BUDGET.tool_kill_grace_seconds .. "s "
      .. tostring(timeout_seconds) .. "s"
      .. " /bin/sh -c " .. util.shellquote(command) .. " 2>&1"
  end
  local ok, pipe = pcall(self.io_popen, bounded_command, "r")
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
  local timed_out = data:find("timeout: sending signal", 1, true) ~= nil
    or (how == "exit" and code == 124)
  if timed_out then
    return { ok = false, output = "", status = 124, truncated = false,
             timed_out = true,
             error = "inspection command exceeded " .. timeout_seconds .. " seconds" }
  end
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
    if result.timed_out then
      self.command_timed_out = name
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
  local timeout_path = self.timeout_path or self:_probe_one("timeout", "gnu coreutils")
  if timeout_path == nil then
    if self.popen_failed then
      return nil, {
        popen = true,
        message = "io.popen is unavailable; the interpreter must have POSIX support "
          .. "for bounded inspection commands",
      }
    end
    local message = self.command_timed_out == "timeout"
      and "GNU timeout did not finish its version check"
      or "GNU timeout (GNU coreutils) not found or not executable; it is required to bound inspection commands"
    return nil, {
      tool = "timeout", dirs = self.tool_dirs, message = message,
      package = "GNU coreutils",
    }
  end
  self.timeout_path = timeout_path

  local stat_path = self:_probe_one("stat", "gnu coreutils")
  if stat_path == nil then
    if self.popen_failed then
      return nil, {
        popen = true,
        message = "io.popen is unavailable; the interpreter must be built with "
          .. "POSIX support for bounded inspection commands",
      }
    end
    local message = self.command_timed_out == "stat"
      and "GNU stat did not finish its version check within the command timeout"
      or "GNU stat (GNU coreutils) not found or not executable"
    return nil, {
      tool = "stat", dirs = self.tool_dirs,
      message = message,
      package = "GNU coreutils",
    }
  end
  local readelf_path = self:_probe_one("readelf", "gnu")
  if readelf_path == nil or not lower(readelf_path):find("readelf", 1, true) then
    self.readelf_error = {
      tool = "readelf", dirs = self.tool_dirs,
      message = self.command_timed_out == "readelf"
        and "GNU readelf did not finish its version check within the command timeout"
        or "GNU readelf (GNU binutils) not found or not executable",
      package = "GNU binutils",
    }
  else
    -- The identity check is about the program, not just its name.
    local verify = self:_run("LC_ALL=C " .. util.shellquote(readelf_path) .. " --version 2>&1", 65536)
    if not verify.ok or not lower(verify.output):find("readelf", 1, true) then
      self.readelf_error = {
        tool = "readelf", dirs = self.tool_dirs,
        message = verify.error or "GNU readelf (GNU binutils) not found or not executable",
        package = "GNU binutils",
      }
      readelf_path = nil
    end
  end
  self.stat_path = stat_path

  local head_path = self:_probe_one("head", "gnu coreutils")
  if head_path == nil then
    self.head_error = {
      tool = "head", dirs = self.tool_dirs,
      message = self.command_timed_out == "head"
        and "GNU head did not finish its version check within the command timeout"
        or "GNU head (GNU coreutils) not found; native header inspection is unavailable",
      package = "GNU coreutils",
    }
  else
    self.head_path = head_path
  end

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
  local mode_hex, size, file_identity = output:match("^(%x+)|(%d+)|([^\n]+)\n?$")
  if mode_hex == nil then
    -- Accept the earlier bounded fixture format as well as the identity-aware
    -- GNU stat format used by current classification.
    mode_hex, size = output:match("^(%x+)%s+(%d+)\n?$")
  end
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
  return kind, tonumber(size), file_identity
end
M._parse_stat_output = parse_stat_output

local function permission_limit(path)
  return "Candidate '" .. path .. "' could not be inspected (permission denied); "
    .. "a process with different permissions could select a file at this path."
end

local function stat_error_kind(output)
  local reason = output:match(".*: ([^\n]+)\n?$")
  return open_error_kind(reason)
end
M._stat_error_kind = stat_error_kind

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
    .. " -L -c '%f|%s|%d:%i:%y:%z' -- " .. util.shellquote(path) .. " 2>&1"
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
  if result.timed_out then
    return {
      kind = "uninspected", blocks = true, size = nil,
      limit = "GNU stat exceeded the " .. BUDGET.tool_timeout_seconds
        .. " second command timeout for candidate '" .. path .. "'.",
    }
  end

  if result.ok then
    local kind, size, file_identity = parse_stat_output(result.output)
    if kind == nil then
      -- Lua 5.1 reports only whether pclose itself succeeded, not the child
      -- command's exit status. Classify the trusted stat diagnostic text too,
      -- so an ordinary missing candidate does not become an inspection limit.
      local error_kind = stat_error_kind(result.output)
      if error_kind == "absent" then
        return { kind = "missing", blocks = false }
      elseif error_kind == "permission" then
        return { kind = "unreadable", blocks = true, limit = permission_limit(path) }
      end
      return {
        kind = "uninspected", blocks = true, size = nil,
        limit = "stat output for candidate '" .. path .. "' could not be parsed.",
      }
    end
    if kind == "fifo" or kind == "socket" or kind == "chardev" or kind == "blockdev" then
      return { kind = kind, blocks = true, size = size, identity = file_identity,
        limit = special_limit(path, kind) }
    end
    if kind ~= "regular" and kind ~= "dir" then
      return {
        kind = "uninspected", blocks = true, size = size, identity = file_identity,
        limit = special_limit(path, kind),
      }
    end
    -- Do not open the candidate in this process after stat: a path can be
    -- replaced with a FIFO between the two operations. `test -r` checks access
    -- without opening the file and is itself run under the command timeout.
    local readable = self:_run("if test -r " .. util.shellquote(path)
      .. "; then printf 'readable\\n'; else printf 'unreadable\\n'; fi", 64,
      BUDGET.access_timeout_seconds)
    if readable.timed_out or readable.truncated or readable.popen_failed
      or not readable.ok then
      return {
        kind = "uninspected", blocks = true, size = size,
        limit = "Candidate '" .. path .. "' could not be checked for readability: "
          .. (readable.error or readable.output),
      }
    end
    if readable.output == "readable\n" then
      return { kind = kind, blocks = false, size = size, readable = true,
        identity = file_identity }
    end
    if readable.output == "unreadable\n" then
      return {
        kind = "unreadable", blocks = true, size = size, identity = file_identity,
        limit = "Candidate '" .. path
          .. "' was not readable at inspection time; its path may have changed since stat.",
      }
    end
    return {
      kind = "uninspected", blocks = true, size = size, identity = file_identity,
      limit = "Candidate '" .. path .. "' returned an unexpected readability result.",
    }
  end

  -- Never open a path whose type stat could not establish.
  local kind = stat_error_kind(result.output)
  if kind == "permission" then
    return { kind = "unreadable", blocks = true, limit = permission_limit(path) }
  end
  if kind == "absent" then return { kind = "missing", blocks = false } end
  return { kind = "uninspected", blocks = true,
    limit = "GNU stat could not classify candidate '" .. path .. "'." }

end

function Adapter:read_prefix(path, limit)
  if type(limit) ~= "number" or limit < 1 or limit > BUDGET.bytecode_prefix_bytes
    or limit ~= math.floor(limit) then
    return nil, "prefix length must be an integer from 1 to "
      .. BUDGET.bytecode_prefix_bytes
  end
  if path ~= "/proc/self/exe" then
    if not self.probed then
      local ok, err = self:probe_tools()
      if not ok then return nil, err.message end
    end
    if self.head_path == nil then
      return nil, self.head_error and self.head_error.message
        or "GNU head is unavailable for bounded native-header inspection"
    end
    local command = "LC_ALL=C " .. util.shellquote(self.head_path)
      .. " -c " .. tostring(limit) .. " -- "
      .. util.shellquote(path) .. " 2>&1"
    local result = self:_run(command, BUDGET.header_capture_bytes,
      BUDGET.header_timeout_seconds)
    self.opens[#self.opens + 1] = { path = path, header = true, ok = result.ok }
    if not result.ok or result.truncated or result.timed_out then
      return nil, result.error or result.output
    end
    if #result.output > limit then
      return nil, "bounded prefix command returned more bytes than requested"
    end
    return result.output
  end
  local data, err = util.readfile_bytes(self.io_open, path, limit, "rb")
  self.opens[#self.opens + 1] = { path = path, header = true, ok = data ~= nil }
  if data == nil then
    return nil, tostring(err)
  end
  return data
end

function Adapter:compile_source(path, expected_size, interpreter, expected_identity,
    include_dependencies)
  if type(expected_size) ~= "number" or expected_size < 0
    or expected_size ~= math.floor(expected_size) then
    return { kind = "unavailable", reason = "source size was unavailable" }
  end
  if expected_size > BUDGET.source_bytes then return { kind = "too_large" } end
  if type(interpreter) ~= "string" or interpreter == ""
    or type(self.source_probe_path) ~= "string" or self.source_probe_path == "" then
    return { kind = "unavailable", reason = "the compile-only helper is unavailable" }
  end
  if type(expected_identity) ~= "string" or expected_identity == "" then
    return { kind = "unavailable", reason = "candidate file identity is unavailable" }
  end
  if not self.probed then
    local ok, err = self:probe_tools()
    if not ok then return { kind = "unavailable", reason = err.message } end
  end
  if self.head_path == nil then
    return { kind = "unavailable", reason = "GNU head is unavailable" }
  end

  local before = self:classify(path)
  if before.kind ~= "regular" or before.size ~= expected_size
    or before.identity ~= expected_identity then
    return { kind = "changed" }
  end

  local size = string.format("%.0f", expected_size)
  local dependency_flag = include_dependencies and " REQUIRE_LENS_SOURCE_DEPENDENCIES=1" or ""
  local command = "unset LUA_INIT LUA_INIT_5_0 LUA_INIT_5_1 LUA_INIT_5_2 "
    .. "LUA_INIT_5_3 LUA_INIT_5_4 LUA_INIT_5_5 LUA_INIT_5_6 LUA_INIT_5_7 "
    .. "LUA_INIT_5_8 LUA_INIT_5_9 REQUIRE_LENS_SOURCE_DEPENDENCIES "
    .. "REQUIRE_LENS_SOURCE_FILE; LC_ALL=C "
    .. util.shellquote(self.head_path)
    .. " -c " .. tostring(BUDGET.source_bytes + 1) .. " -- "
    .. util.shellquote(path) .. " 2>/dev/null | REQUIRE_LENS_SOURCE_SIZE=" .. size
    .. dependency_flag
    .. " " .. util.shellquote(interpreter) .. " -- "
    .. util.shellquote(self.source_probe_path)
  local result = self:_run(command, source.MAX_RESULT_BYTES, BUDGET.source_timeout_seconds)
  if result.popen_failed or result.timed_out or result.truncated or not result.ok then
    return { kind = "unavailable", reason = result.timed_out and "timeout"
      or result.error or "the compile-only process failed" }
  end
  local checked = source.parse_output(result.output)
  if checked.kind == "unavailable" then return checked end

  local current = self:classify(path)
  if current.kind ~= "regular" or current.size ~= expected_size
    or current.identity ~= expected_identity then
    return { kind = "changed" }
  end
  return checked
end

function Adapter:read_header(path)
  return self:read_prefix(path, BUDGET.header_bytes)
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
  if self.readelf_path == nil then
    return {
      ok = false, tool_error = self.readelf_error or {
        tool = "readelf", message = "GNU readelf is unavailable", package = "GNU binutils",
      },
      output = "", status = nil, truncated = false,
    }
  end
  local command = "LC_ALL=C " .. util.shellquote(self.readelf_path)
    .. " --wide --dyn-syms -- " .. util.shellquote(path) .. " 2>&1"
  local result = self:_run(command, BUDGET.readelf_output_bytes)
  result.path = path
  return result
end

function Adapter:readelf_dynamic(path)
  if not self.probed then
    local ok, err = self:probe_tools()
    if not ok then
      return { ok = false, tool_error = err, output = "", status = nil, truncated = false }
    end
  end
  if self.readelf_path == nil then
    return {
      ok = false, tool_error = self.readelf_error or {
        tool = "readelf", message = "GNU readelf is unavailable", package = "GNU binutils",
      },
      output = "", status = nil, truncated = false,
    }
  end
  local command = "LC_ALL=C " .. util.shellquote(self.readelf_path)
    .. " --wide --dynamic -- " .. util.shellquote(path) .. " 2>&1"
  local result = self:_run(command, BUDGET.readelf_output_bytes)
  result.path = path
  return result
end

return M
