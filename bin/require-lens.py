#!/usr/bin/env python3
"""Portable Require Lens launcher for Python 3.9+ and a trusted Lua runtime."""

import argparse
import errno
import json
import math
import os
from pathlib import Path, PureWindowsPath
import re
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time

LIMIT = 64 * 1024 * 1024
MACH_MAGIC = {
    b"\xce\xfa\xed\xfe": "<", b"\xcf\xfa\xed\xfe": "<",
    b"\xfe\xed\xfa\xce": ">", b"\xfe\xed\xfa\xcf": ">",
}
FAT_MAGIC = {b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
             b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}
SOURCE_LIMIT = 1024 * 1024
SOURCE_TIMEOUT = 5
SOURCE_RESULT_LIMIT = 16384
SNAPSHOT_LIMIT = 8 * 1024 * 1024
SNAPSHOT_COMPARE_TIMEOUT = 10
SNAPSHOT_COMPARE_OUTPUT_LIMIT = 8 * 1024 * 1024
SNAPSHOT_CHANGE_LIMIT = 4096
SNAPSHOT_VALUE_TYPES = {
    "nil", "string", "number", "boolean", "table", "function", "userdata", "thread",
}

SNAPSHOT_COMPARE_SCRIPT = """\
local diagnostics = dofile(arg[1])
local function read_snapshot(path)
  local file, err = io.open(path, "rb")
  if not file then error("cannot open staged snapshot", 0) end
  local data = file:read(%d)
  file:close()
  if data == nil then data = "" end
  if #data > %d then error("snapshot input limit exceeded", 0) end
  return data
end
local result, err = diagnostics.compare_snapshot_json(
  read_snapshot(arg[2]), read_snapshot(arg[3]))
if result == nil then error("invalid snapshot input", 0) end
local output, output_error = diagnostics.encode_json(result)
if output == nil then error("snapshot comparison output limit exceeded", 0) end
io.write(output, string.char(10))
""" % (SNAPSHOT_LIMIT + 1, SNAPSHOT_LIMIT)


def is_lua_init_name(name):
    return re.fullmatch(r"LUA_INIT(?:_5_[0-9])?", name, re.IGNORECASE) is not None


def open_regular(path):
    if not stat.S_ISREG(os.stat(path).st_mode):
        raise OSError(errno.EINVAL, "expected a regular file")
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_BINARY", 0))
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError(errno.EINVAL, "file type changed during inspection")
        return os.fdopen(fd, "rb")
    except BaseException:
        os.close(fd)
        raise


def read_snapshot(path):
    """Read one bounded JSON snapshot from a regular file without following a FIFO race."""
    try:
        with open_regular(path) as source:
            before = os.fstat(source.fileno())
            if before.st_size > SNAPSHOT_LIMIT:
                raise ValueError("snapshot file exceeds the 8 MiB limit")
            data = source.read(SNAPSHOT_LIMIT + 1)
            after = os.fstat(source.fileno())
    except OSError as exc:
        raise ValueError("cannot read snapshot input (filesystem error %d)" % exc.errno) from exc
    if (stat_identity(before) != stat_identity(after)
            or len(data) != after.st_size or len(data) > SNAPSHOT_LIMIT):
        raise ValueError("snapshot file changed or exceeded the 8 MiB limit while reading")
    return data


def read_install_version(root):
    """Read a bounded regular version file from a checkout or installed prefix."""
    candidates = (root / "VERSION", root / "share" / "require-lens" / "VERSION")
    for path in candidates:
        try:
            with open_regular(path) as source:
                value = source.read(257)
            if len(value) <= 256:
                return value.decode("utf-8", "strict").strip() or "unknown"
        except (OSError, UnicodeError):
            continue
    return "unknown"


def redact_snapshot_comparison(report):
    """Replace private loaded/preload module names in JSON Pointer paths."""
    replacements = {}
    runtime_replacements = {}
    for field in ("left_runtime", "right_runtime"):
        value = report.get(field)
        if isinstance(value, str):
            if value not in runtime_replacements:
                runtime_replacements[value] = "<runtime-%d>" % (len(runtime_replacements) + 1)
            report[field] = runtime_replacements[value]
    for change in report.get("changes", []):
        path = change.get("path")
        if not isinstance(path, str):
            continue
        for collection in ("loaded", "preload"):
            prefix = "/package/" + collection + "/"
            if not path.startswith(prefix):
                continue
            end = path.find("/", len(prefix))
            if end < 0:
                end = len(path)
            module = path[len(prefix):end]
            if module not in replacements:
                replacements[module] = "<module-%d>" % (len(replacements) + 1)
            change["path"] = prefix + replacements[module] + path[end:]
            break
    report["redacted"] = True


def valid_snapshot_comparison(report):
    """Validate the helper protocol before rendering or redacting its output."""
    if not isinstance(report, dict):
        return False
    required = {"schema_version", "operation", "outcome", "changes", "truncated",
                "values_included", "limits"}
    allowed = required | {"left_runtime", "right_runtime", "redacted"}
    if not required.issubset(report) or not set(report).issubset(allowed):
        return False
    if (isinstance(report["schema_version"], bool)
            or not isinstance(report["schema_version"], int)
            or report["schema_version"] != 1
            or report["operation"] != "compare-snapshots"
            or report["outcome"] not in ("identical", "different", "incomplete")
            or not isinstance(report["truncated"], bool)
            or report["values_included"] is not False
            or ("redacted" in report and report["redacted"] is not True)):
        return False
    for field in ("left_runtime", "right_runtime"):
        value = report.get(field)
        if value is not None:
            if not isinstance(value, str) or len(value) > 256:
                return False
            try:
                value.encode("utf-8", "strict")
            except UnicodeError:
                return False
    limits = report["limits"]
    if (not isinstance(limits, dict)
            or set(limits) != {"entry_limit", "change_limit", "truncated"}
            or not isinstance(limits["truncated"], bool)):
        return False
    for field in ("entry_limit", "change_limit"):
        value = limits[field]
        if isinstance(value, bool) or not isinstance(value, int) or not 1 <= value <= 100000:
            return False
    changes = report["changes"]
    if not isinstance(changes, list) or len(changes) > SNAPSHOT_CHANGE_LIMIT:
        return False
    for change in changes:
        if not isinstance(change, dict) or not isinstance(change.get("path"), str):
            return False
        path = change["path"]
        if len(path) > 1024 * 1024:
            return False
        try:
            path.encode("utf-8", "strict")
        except UnicodeError:
            return False
        state = change.get("state")
        if state in ("added", "removed") and set(change) == {
                "path", "state", "value_type", "truthy"}:
            if not isinstance(change["value_type"], str) or change[
                    "value_type"] not in SNAPSHOT_VALUE_TYPES or not isinstance(
                    change["truthy"], bool):
                return False
            continue
        if (set(change) - {"path", "state", "before_type", "after_type",
                           "before_length", "after_length", "before", "after"}
                or not {"path", "state", "before_type", "after_type"}.issubset(change)
                or not isinstance(state, str)
                or state not in ("added", "removed", "changed")
                or not isinstance(change["before_type"], str)
                or change["before_type"] not in SNAPSHOT_VALUE_TYPES
                or not isinstance(change["after_type"], str)
                or change["after_type"] not in SNAPSHOT_VALUE_TYPES):
            return False
        before_type, after_type = change["before_type"], change["after_type"]
        if ((state == "added" and (before_type != "nil" or after_type == "nil"))
                or (state == "removed" and (before_type == "nil" or after_type != "nil"))
                or (state == "changed" and (before_type == "nil" or after_type == "nil"))):
            return False
        for side, value_type in (("before", before_type), ("after", after_type)):
            length_field = side + "_length"
            if length_field in change and (value_type != "string"
                                           or isinstance(change[length_field], bool)
                                           or not isinstance(change[length_field], int)
                                           or change[length_field] < 0):
                return False
            if value_type == "string" and length_field not in change:
                return False
            if value_type in ("boolean", "number"):
                if side not in change:
                    return False
                value = change[side]
                if value_type == "boolean" and not isinstance(value, bool):
                    return False
                if value_type == "number" and (
                        isinstance(value, bool) or not isinstance(value, (int, float))
                        or (isinstance(value, float) and not math.isfinite(value))):
                    return False
            elif side in change:
                return False
    if report["outcome"] == "identical" and (changes or report["truncated"]):
        return False
    if report["outcome"] == "different" and (not changes or report["truncated"]):
        return False
    if report["outcome"] == "incomplete" and not report["truncated"]:
        return False
    return limits["truncated"] == report["truncated"]


def render_snapshot_comparison(report):
    """Render a bounded, terminal-safe summary of a snapshot comparison."""
    outcome = report.get("outcome", "incomplete")
    lines = ["Snapshot comparison: " + outcome]
    left = report.get("left_runtime")
    right = report.get("right_runtime")
    if isinstance(left, str) or isinstance(right, str):
        lines.append("Runtime: %s -> %s" % (
            ascii(left) if isinstance(left, str) else "unknown",
            ascii(right) if isinstance(right, str) else "unknown"))
    changes = report.get("changes", [])
    if not changes:
        lines.append("No observed package or runtime differences.")
    else:
        lines.append("Changes: %d%s" % (
            len(changes), " (truncated)" if report.get("truncated") else ""))
        for item in changes[:256]:
            path = item.get("path", "")
            state = item.get("state", "changed")
            detail = state
            before_type = item.get("before_type")
            after_type = item.get("after_type")
            if isinstance(before_type, str) and isinstance(after_type, str):
                detail += " (%s -> %s)" % (before_type, after_type)
            elif isinstance(item.get("value_type"), str):
                detail += " (%s, truthy=%s)" % (
                    item["value_type"], "yes" if item.get("truthy") else "no")
            before_length = item.get("before_length")
            after_length = item.get("after_length")
            if isinstance(before_length, int) or isinstance(after_length, int):
                detail += " (%s bytes -> %s bytes)" % (
                    before_length if isinstance(before_length, int) else "absent",
                    after_length if isinstance(after_length, int) else "absent")
            lines.append("  %s: %s" % (ascii(path[:256]), detail))
        if len(changes) > 256:
            lines.append("  … %d additional changes omitted" % (len(changes) - 256))
    if report.get("truncated"):
        lines.append("The comparison is incomplete because an input or limit was truncated.")
    if report.get("redacted"):
        lines.append("Private loaded and preload module names were redacted.")
    return chr(10).join(lines) + chr(10)


def terminate_process_group(child):
    """Stop the diagnostic child and its descendants where the OS permits."""
    try:
        if os.name == "posix":
            os.killpg(child.pid, signal.SIGKILL)
        elif child.poll() is None:
            child.kill()
    except ProcessLookupError:
        pass


def run_bounded_process(command, cwd, env, timeout, stdout_limit, stderr_limit):
    """Capture bounded child output without buffering an unbounded pipe."""
    with subprocess.Popen(
            command, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            start_new_session=(os.name == "posix")) as child:
        readers = []
        started_readers = []
        try:
            limits = {"stdout": stdout_limit, "stderr": stderr_limit}
            output = {"stdout": bytearray(), "stderr": bytearray()}
            completed = set()
            failures = []
            lock = threading.Lock()
            changed = threading.Event()
            overflow = threading.Event()
            read_failure = threading.Event()

            def collect(name, stream):
                try:
                    while True:
                        chunk = stream.read1(65536)
                        if not chunk:
                            break
                        remaining = limits[name] + 1 - len(output[name])
                        if remaining > 0:
                            output[name].extend(chunk[:remaining])
                        if len(output[name]) > limits[name]:
                            overflow.set()
                            break
                except (OSError, ValueError) as exc:
                    with lock:
                        failures.append(exc)
                    read_failure.set()
                finally:
                    with lock:
                        completed.add(name)
                    changed.set()

            readers = [
                threading.Thread(target=collect, args=("stdout", child.stdout), daemon=True),
                threading.Thread(target=collect, args=("stderr", child.stderr), daemon=True),
            ]
            for reader in readers:
                reader.start()
                started_readers.append(reader)

            deadline = time.monotonic() + timeout
            timed_out = False
            while True:
                if overflow.is_set() or read_failure.is_set():
                    break
                with lock:
                    done = len(completed) == 2
                if child.poll() is not None and done:
                    break
                if time.monotonic() >= deadline:
                    timed_out = True
                    break
                changed.wait(0.025)

            if overflow.is_set() or read_failure.is_set() or timed_out:
                terminate_process_group(child)
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                terminate_process_group(child)
                child.wait()
            for reader in readers:
                reader.join(timeout=1)
            if timed_out:
                raise ValueError("snapshot comparison exceeded its %.1f second limit" % timeout)
            if overflow.is_set():
                raise ValueError("snapshot comparison exceeded its output limit")
            if failures:
                raise ValueError("could not capture snapshot comparison output")
            if any(reader.is_alive() for reader in readers):
                raise ValueError("snapshot comparison left an output pipe open")
            return bytes(output["stdout"]), bytes(output["stderr"]), child.returncode
        except BaseException:
            terminate_process_group(child)
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                terminate_process_group(child)
                child.wait()
            raise
        finally:
            for stream in (child.stdout, child.stderr):
                if stream is not None:
                    try:
                        stream.close()
                    except (OSError, ValueError):
                        pass
            for reader in started_readers:
                reader.join(timeout=1)


def compare_snapshots(lua, root, paths, output_format, redact):
    diagnostics = root / "src" / "diagnostics.lua"
    if not diagnostics.is_file():
        diagnostics = root / "share" / "require-lens" / "diagnostics.lua"
    if not diagnostics.is_file():
        raise ValueError("the cooperative diagnostics library is missing")
    left, right = (read_snapshot(path) for path in paths)
    clean_env = os.environ.copy()
    for name in tuple(clean_env):
        if is_lua_init_name(name):
            del clean_env[name]
    with tempfile.TemporaryDirectory(prefix="require-lens snapshot ") as name:
        directory = Path(name)
        script = directory / "compare.lua"
        left_path = directory / "left.json"
        right_path = directory / "right.json"
        script.write_text(SNAPSHOT_COMPARE_SCRIPT, encoding="utf-8")
        left_path.write_bytes(left)
        right_path.write_bytes(right)
        command = [str(lua), "--", str(script), str(diagnostics),
                   str(left_path), str(right_path)]
        stdout, stderr, returncode = run_bounded_process(
            command, directory, clean_env, SNAPSHOT_COMPARE_TIMEOUT,
            SNAPSHOT_COMPARE_OUTPUT_LIMIT, 65536)
        if returncode != 0:
            raise ValueError("snapshot JSON is invalid or unsupported")
    def reject_nonfinite(value):
        raise ValueError("non-finite JSON number")

    try:
        report = json.loads(stdout.decode("utf-8"), parse_constant=reject_nonfinite)
    except (UnicodeError, ValueError, json.JSONDecodeError) as exc:
        raise ValueError("snapshot comparison returned invalid JSON") from exc
    if not valid_snapshot_comparison(report):
        raise ValueError("snapshot comparison returned an invalid response")
    if redact:
        redact_snapshot_comparison(report)
    if output_format == "json":
        sys.stdout.buffer.write(json.dumps(report, ensure_ascii=False, sort_keys=True,
                                           separators=(",", ":")).encode("utf-8") + bytes((10,)))
    else:
        sys.stdout.buffer.write(render_snapshot_comparison(report).encode("utf-8"))
    return {"identical": 0, "different": 1, "incomplete": 3}.get(
        report.get("outcome"), 3)


def identity(path, target_cpu=None):
    """Return a format, machine and file type from a bounded header read."""
    with open_regular(path) as binary:
        header = binary.read(64)
        magic = header[:4]
        if magic in FAT_MAGIC:
            if target_cpu is None:
                return "universal Mach-O", None, None
            endian = ">" if magic[:1] == b"\xca" else "<"
            wide = magic in (b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca")
            field = endian + ("IIQQII" if wide else "IIIII")
            width = struct.calcsize(field)
            if len(header) < 8:
                return None
            count, = struct.unpack_from(endian + "I", header, 4)
            if not 0 < count <= 128:
                return None
            binary.seek(8)
            table = binary.read(count * width)
            if len(table) != count * width:
                return None
            slices = [row for row in struct.iter_unpack(field, table) if row[0] == target_cpu]
            if not slices:
                return "universal Mach-O", None, None
            if len(slices) != 1:
                return None
            offset, size = slices[0][2:4]
            if offset < 8 + len(table) or size < 28 or offset + size > os.fstat(binary.fileno()).st_size:
                return None
            binary.seek(offset)
            header = binary.read(min(size, 64))
            magic = header[:4]
            if magic not in MACH_MAGIC or struct.unpack_from(MACH_MAGIC[magic] + "I", header, 4)[0] != target_cpu:
                return None
        if magic in MACH_MAGIC:
            if len(header) < (32 if magic in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf") else 28):
                return None
            cpu, _, filetype = struct.unpack_from(MACH_MAGIC[magic] + "III", header, 4)
            return "Mach-O", cpu, filetype
        if header[:2] == b"MZ" and len(header) == 64:
            offset, = struct.unpack_from("<I", header, 60)
            if not 64 <= offset <= 1024 * 1024:
                return None
            binary.seek(offset)
            coff = binary.read(26)
            if len(coff) == 26 and coff[:4] == b"PE\0\0":
                machine, = struct.unpack_from("<H", coff, 4)
                flags, optional_magic = struct.unpack_from("<HH", coff, 22)
                if optional_magic in (0x10B, 0x20B):
                    return "PE", machine, flags
            return None
        if magic == b"\x7fELF" and len(header) >= 20:
            return "ELF", None, None
        return None


def tool_output(command):
    """Read only a bounded amount of output from a static inspection tool."""
    try:
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
            deadline = threading.Timer(10, process.kill)
            deadline.start()
            try:
                budget = 2 * 1024 * 1024
                output = process.stdout.read(budget + 1)
                if len(output) > budget:
                    process.kill()
                    return None
                if process.wait() == 0:
                    return output.decode("ascii", errors="replace").replace("\r\n", "\n")
            finally:
                deadline.cancel()
    except OSError:
        pass
    return None


def native_symbols(path, file_format, cpu):
    path = os.path.abspath(path)
    if file_format == "Mach-O" and sys.platform == "darwin":
        arch = {0x01000007: "x86_64", 0x0100000C: "arm64"}.get(cpu)
        if arch:
            output = tool_output(["/usr/bin/nm", "-arch", arch, "-m", path])
            if output is not None:
                exports, imports = parse_macho_symbols(output)
                return "Mach-O symbol table", exports, imports
    if file_format == "PE" and os.name == "nt":
        # Use a system-installed tool only. An arbitrary project directory may
        # contain a same-named executable.
        roots = [os.environ.get("ProgramFiles"), os.environ.get("ProgramW6432")]
        for root in dict.fromkeys(filter(None, roots)):
            tool = Path(root) / "LLVM/bin/llvm-readobj.exe"
            if not tool.is_file():
                continue
            output = tool_output([str(tool), "--coff-exports", "--coff-imports", path])
            if output and "Format: COFF-" in output:
                exports = re.findall(r"(?m)^  Name: (luaopen_\w+)\r?\n  RVA: 0x[0-9A-Fa-f]+", output)
                imports = re.findall(r"(?m)^  Symbol: (lua_\w+) \(", output)
                return "PE export and import tables", exports, imports
    return None


def parse_macho_symbols(output):
    """Extract only Lua exports and imports from bounded `nm -m` output."""
    exports = re.findall(
        r"(?m)^.*\(__TEXT,__text\) external _(luaopen_\w+)(?:\s|$)", output)
    imports = re.findall(
        r"(?m)^.*\((?:prebound\s+)?undefined(?:\s+\[[^\]]+\])*\)"
        r"\s+external _(lua_\w+)(?:\s|$)", output)
    return exports, imports


def inspect_native(path, interpreter):
    if os.stat(path).st_size > LIMIT:
        return "unknown", "file exceeds the 64 MiB inspection budget."
    if interpreter is None:
        return "unknown", "interpreter header could not be identified."
    target_format, target_cpu, _ = interpreter
    module = identity(path, target_cpu)
    if module is None:
        return "unknown", "native object header could not be identified."
    file_format, cpu, filetype = module
    if target_format == "universal Mach-O":
        return "unknown", "the interpreter is universal and its active slice was not established."
    if file_format == "universal Mach-O" and target_format == "Mach-O":
        return "mismatch", "universal Mach-O has no slice for the interpreter CPU."
    if file_format != target_format:
        return "mismatch", f"{file_format} cannot be loaded by the {target_format} target."
    supported_pe = {0x8664, 0xAA64, 0x14C}
    if file_format == "PE" and {cpu, target_cpu} <= supported_pe and cpu != target_cpu:
        return "mismatch", f"PE machine 0x{cpu:x} differs from interpreter machine 0x{target_cpu:x}."
    if file_format == "Mach-O" and cpu != target_cpu:
        return "mismatch", f"Mach-O CPU 0x{cpu:x} differs from interpreter CPU 0x{target_cpu:x}."
    if file_format == "Mach-O" and filetype not in (6, 8):
        return "mismatch", "Mach-O file is neither a dynamic library nor a bundle."
    if file_format == "PE" and not filetype & 0x2000:
        return "mismatch", "PE file lacks the DLL flag."
    facts = native_symbols(path, file_format, cpu)
    if facts:
        table, exports, imports = facts
        imports = set(imports) & {"lua_newuserdata", "lua_newuserdatauv"}
        exports = sorted(set(exports))
        if sum(map(len, exports)) + len(exports) > 65536:
            return "unknown", "symbol list exceeds the inspection budget."
        return "symbols", "|".join((table, ",".join(exports), ",".join(sorted(imports))))
    return "unknown", f"{file_format} header found. Export inspection was unavailable."


def classify(path):
    info = os.stat(path)
    if stat.S_ISDIR(info.st_mode):
        # Windows CRT fopen rejects directories. Lua on POSIX can select one.
        if os.name == "nt":
            return "missing", ""
        if os.access(path, os.R_OK):
            return "dir", str(info.st_size)
        return "unknown", "cannot inspect directory permissions."
    if not stat.S_ISREG(info.st_mode):
        return "unknown", "special file was skipped."
    # O_NONBLOCK avoids waiting on a FIFO substituted after stat on POSIX.
    with open_regular(path) as candidate:
        info = os.fstat(candidate.fileno())
        return "regular", f"{info.st_size}|{stat_identity(info)}"


def stat_identity(info):
    return ":".join(str(value) for value in (
        info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns
    ))


def windows_path_is_reserved(path):
    checker = getattr(os.path, "isreserved", None)
    if checker is not None:
        return checker(path)
    return PureWindowsPath(path).is_reserved()


def decode_compile_response(output):
    """Decode the one-line helper protocol across Unix and Windows text streams."""
    try:
        response = output.decode("ascii")
    except UnicodeError:
        return None, "compile-only process returned non-ASCII output"
    if response.endswith("\r\n"):
        response = response[:-2]
    elif response.endswith("\n"):
        response = response[:-1]
    else:
        return None, "compile-only process returned an unterminated result"
    if "\r" in response or "\n" in response:
        return None, "compile-only process returned multiple lines"
    return response, None


def compile_source(path, expected_size, expected_identity, lua, probe_path, base_env,
                  include_dependencies=False):
    if not isinstance(expected_size, int) or expected_size < 0:
        return "unknown", "invalid source size"
    if expected_size > SOURCE_LIMIT:
        return "limit", ""
    if not isinstance(expected_identity, str) or not re.fullmatch(r"[-0-9:]{1,128}", expected_identity):
        return "unknown", "candidate file identity is unavailable"
    if not probe_path.is_file():
        return "unknown", "compile-only helper is unavailable"
    try:
        with open_regular(path) as candidate:
            before = os.fstat(candidate.fileno())
            if before.st_size != expected_size or stat_identity(before) != expected_identity:
                return "changed", ""
            data = candidate.read(SOURCE_LIMIT + 1)
            during = os.fstat(candidate.fileno())
        if stat_identity(during) != expected_identity:
            return "changed", ""
        if len(data) != expected_size:
            return "changed", ""
    except OSError as exc:
        return "unknown", f"source file could not be read (error {exc.errno})"

    env = base_env.copy()
    for name in tuple(env):
        if is_lua_init_name(name) \
                or name in ("REQUIRE_LENS_SOURCE_DEPENDENCIES",
                            "REQUIRE_LENS_SOURCE_FILE"):
            del env[name]
    env["REQUIRE_LENS_SOURCE_SIZE"] = str(expected_size)
    if include_dependencies:
        env["REQUIRE_LENS_SOURCE_DEPENDENCIES"] = "1"
    try:
        with tempfile.TemporaryDirectory(prefix="require-lens source ") as directory:
            source_path = Path(directory) / "candidate.lua"
            with source_path.open("xb") as transfer:
                transfer.write(data)
            env["REQUIRE_LENS_SOURCE_FILE"] = str(source_path)
            with subprocess.Popen([str(lua), "--", str(probe_path)],
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, env=env) as child:
                try:
                    output, _ = child.communicate(timeout=SOURCE_TIMEOUT)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.communicate()
                    return "unknown", "compile-only check exceeded its time limit"
            if child.returncode != 0:
                return "unknown", "compile-only process exited with status " \
                    + str(child.returncode)
            if len(output) > SOURCE_RESULT_LIMIT:
                return "unknown", "compile-only process exceeded its response limit"
    except OSError:
        return "unknown", "target interpreter could not start the compile-only check"

    response, protocol_error = decode_compile_response(output)
    if protocol_error is not None:
        return "unknown", protocol_error
    if response == "OK":
        result = ("ok", "")
    elif response == "OK-DEPS-ERROR":
        result = ("deps-error", "")
    elif response.startswith("OK-DEPS "):
        result = ("deps", response[8:])
    elif response == "LIMIT":
        result = ("limit", "")
    elif response == "SYNTAX":
        result = ("syntax", "")
    else:
        match = re.fullmatch(r"SYNTAX ([0-9]{1,9})", response)
        if match:
            result = ("syntax", match.group(1))
        elif response == "UNKNOWN file-changed":
            result = ("changed", "")
        elif response.startswith("UNKNOWN "):
            result = ("unknown", response[8:64])
        else:
            return "unknown", "compile-only process returned an invalid result"

    try:
        with open_regular(path) as current_file:
            current = os.fstat(current_file.fileno())
            if stat_identity(current) != expected_identity:
                return "changed", ""
    except OSError:
        return "changed", ""
    return result


def respond(op, raw, interpreter, lua, probe_path, base_env,
            expected_size=None, expected_identity=None, include_dependencies=False):
    try:
        path = raw.decode("mbcs") if os.name == "nt" else os.fsdecode(raw)
        if os.name == "nt":
            if windows_path_is_reserved(path) or path.replace("/", "\\").startswith(("\\\\",)):
                return "unknown", "Windows device and UNC paths are outside portable inspection."
        if op == b"stat":
            return classify(path)
        if op == b"prefix":
            with open_regular(path) as candidate:
                data = candidate.read(64)
            return "prefix", data.hex()
        if op == b"compile":
            return compile_source(path, expected_size, expected_identity,
                                 lua, probe_path, base_env, include_dependencies)
        if op == b"native":
            return inspect_native(path, interpreter)
        return "unknown", "unrecognized inspection request."
    except OSError as exc:
        if op == b"stat" and exc.errno in (errno.ENOENT, errno.ENOTDIR):
            return "missing", ""
        return "unknown", f"filesystem inspection failed (error {exc.errno})."
    except UnicodeError:
        return "unknown", "path cannot be represented in the Windows ANSI code page."


def run(lua, bundle, output_format, module, redact=False, source_dependencies=False,
        dependency_graph=False, dependency_graph_depth=None):
    env = os.environ.copy()
    suppressed = []
    for name in sorted(env):
        if is_lua_init_name(name):
            suppressed.append(name)
            del env[name]
    command = [str(lua), "--", str(bundle), "--rl-portable",
               "--rl-suppressed=" + ",".join(suppressed),
               "--lua", str(lua), "--format", output_format]
    if redact:
        command.append("--redact")
    if source_dependencies and not dependency_graph:
        command.append("--source-dependencies")
    if dependency_graph or dependency_graph_depth is not None:
        command.append("--dependency-graph")
    if dependency_graph_depth is not None:
        command.extend(["--dependency-graph-depth", str(dependency_graph_depth)])
    command.extend(["--", module])
    probe_path = bundle.parent / "compile-probe.lua"
    with subprocess.Popen(command, env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE) as child:
        try:
            interpreter = identity(lua)
            while True:
                line = child.stdout.readline()
                if not line:
                    break
                if not line.startswith(b"RL "):
                    sys.stdout.buffer.write(line.replace(b"\r\n", b"\n"))
                    continue
                if len(line) > 16384:
                    raise ValueError("portable protocol request exceeded the line limit")
                fields = line.rstrip(b"\r\n").split(b" ", 3)
                if len(fields) not in (3, 4) or fields[0] != b"RL":
                    raise ValueError("malformed portable protocol request")
                _, operation, encoded = fields[:3]
                expected_size = None
                expected_identity = None
                include_dependencies = False
                if operation == b"compile":
                    match = (re.fullmatch(rb"([0-9]{1,10})\|([-0-9:]{1,128})\|([01])", fields[3])
                             if len(fields) == 4 else None)
                    if match is None:
                        child.stdin.write(b"unknown malformed-size\n")
                        child.stdin.flush()
                        continue
                    expected_size = int(match.group(1))
                    expected_identity = match.group(2).decode("ascii")
                    include_dependencies = match.group(3) == b"1"
                elif len(fields) != 3:
                    child.stdin.write(b"unknown unexpected-argument\n")
                    child.stdin.flush()
                    continue
                raw_path = bytes.fromhex(encoded.decode("ascii"))
                status, detail = respond(operation, raw_path, interpreter, lua,
                                         probe_path, env, expected_size, expected_identity,
                                         include_dependencies)
                response = f"{status} {detail}\n".encode("ascii")
                if len(response) > 16384:
                    response = b"unknown response-too-large\n"
                child.stdin.write(response)
                child.stdin.flush()
            return child.wait()
        finally:
            if child.poll() is None:
                child.kill()


def main():
    root = Path(__file__).resolve().parent.parent
    version = read_install_version(root)
    parser = argparse.ArgumentParser(
        prog="require-lens",
        description="Inspect module resolution in a trusted standalone Lua process.",
        allow_abbrev=False,
    )
    parser.add_argument("--version", action="version",
                        version="require-lens " + version)
    parser.add_argument("--lua", type=Path, required=True,
                        help="absolute path to a trusted standalone Lua interpreter")
    parser.add_argument("--format", choices=("text", "json"), default="text")
    parser.add_argument("--redact", action="store_true",
                        help="redact paths and recognized secret values before rendering")
    parser.add_argument("--source-dependencies", action="store_true",
                        help="list literal require calls in the selected source file")
    parser.add_argument("--dependency-graph", action="store_true",
                        help="resolve direct literal calls from the selected source")
    parser.add_argument("--dependency-graph-depth", type=int, choices=(1, 2, 3),
                        help="emit a recursive graph (schema v4), bounded to depth 1-3")
    parser.add_argument("--compare-snapshots", nargs=2,
                        metavar=("LEFT.json", "RIGHT.json"),
                        help="compare two saved, bounded cooperative snapshot files")
    parser.add_argument("module", nargs="?")
    args = parser.parse_args()
    if not args.lua.is_absolute() or not args.lua.is_file():
        parser.error("--lua must be an absolute path to a trusted standalone Lua executable")
    if args.compare_snapshots is not None:
        if (args.module is not None or args.source_dependencies or args.dependency_graph
                or args.dependency_graph_depth is not None):
            parser.error("--compare-snapshots cannot be combined with a module analysis option")
        try:
            return compare_snapshots(args.lua, root, args.compare_snapshots,
                                     args.format, args.redact)
        except OSError as exc:
            parser.error("could not compare snapshots (filesystem/process error %s)" %
                         (exc.errno if exc.errno is not None else "unknown"))
        except subprocess.SubprocessError:
            parser.error("could not compare snapshots (subprocess error)")
        except ValueError as exc:
            parser.error("could not compare snapshots: " + str(exc))
    if args.module is None:
        parser.error("a module name is required unless --compare-snapshots is used")
    if not re.fullmatch(r"[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*", args.module) or len(args.module) > 255:
        parser.error("invalid module name")
    bundle = root / "share" / "require-lens" / "require-lens.lua"
    if not bundle.is_file():
        bundle = root / "build" / "require-lens.lua"
    if not bundle.is_file():
        parser.error("bundle missing; build it with tools/bundle.lua or use a release archive")
    try:
        return run(args.lua, bundle, args.format, args.module, args.redact,
                   args.source_dependencies, args.dependency_graph,
                   args.dependency_graph_depth)
    except (OSError, ValueError) as exc:
        parser.error(f"could not run diagnosis: {exc}")


if __name__ == "__main__":
    sys.exit(main())
