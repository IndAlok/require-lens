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
                changed.clear()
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
            cls, encoding, version = header[4:7]
            if cls not in (1, 2) or encoding not in (1, 2) or version != 1:
                return None
            typ, machine = struct.unpack_from(("<" if encoding == 1 else ">") + "HH", header, 16)
            return "ELF", (cls, encoding, machine), typ
        return None


def tool_output(command, raw=False, limit=None):
    """Read only a bounded amount of output from a static inspection tool."""
    try:
        with subprocess.Popen(command, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT if raw else subprocess.DEVNULL,
                              env={**os.environ, "LC_ALL": "C"}) as process:
            deadline = threading.Timer(10, process.kill)
            deadline.start()
            try:
                budget = limit or (65536 if raw else 2 * 1024 * 1024)
                output = process.stdout.read(budget + 1)
                if len(output) > budget:
                    process.kill()
                    return None
                if process.wait() == 0:
                    if raw:
                        return output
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
                imports = re.findall(r"(?m)^  Symbol: (lua(?:L|JIT)?_\w+) \(", output)
                return "PE export and import tables", exports, imports
    return None


def parse_macho_symbols(output):
    """Extract only Lua exports and imports from bounded `nm -m` output."""
    exports = re.findall(
        r"(?m)^.*\(__TEXT,__text\) external _(luaopen_\w+)(?:\s|$)", output)
    imports = re.findall(
        r"(?m)^.*\((?:prebound\s+)?undefined(?:\s+\[[^\]]+\])*\)"
        r"\s+external _(lua(?:L|JIT)?_\w+)(?:\s|$)", output)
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
    if file_format == "ELF":
        if cpu != target_cpu or filetype != 3:
            return "mismatch", "ELF class, byte order, machine or object type is incompatible."
        return "elf", ""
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
        imports = set(imports)
        exports = sorted(set(exports))
        if sum(len(x) + 1 for x in [*imports, *exports]) > 15000:
            return "unknown", "symbol list exceeds the inspection budget."
        return "symbols", "|".join((table, ",".join(exports), ",".join(sorted(imports))))
    return "unknown", f"{file_format} header found. Export inspection was unavailable."


def dependency_declarations(path, interpreter, metadata=False):
    """Read dependency declarations from one PE image or one Mach-O slice."""
    if interpreter is None:
        return None
    target_format, target_cpu, _ = interpreter
    if target_format not in ("PE", "Mach-O"):
        return None
    with open_regular(path) as handle:
        file_size = os.fstat(handle.fileno()).st_size
        if not 0 < file_size <= LIMIT:
            return None

        def read(at, size):
            if at < 0 or size < 0 or at + size > file_size or size > 65536:
                raise ValueError("invalid native file range")
            handle.seek(at)
            data = handle.read(size)
            if len(data) != size:
                raise ValueError("short native file read")
            return data

        dependencies = []
        attributes = []

        def add(kind, name):
            if not name or len(name) > 1024 or len(dependencies) >= 48:
                raise ValueError("dependency declaration limit")
            dependencies.append((kind, name))

        if target_format == "Mach-O":
            header = read(0, min(64, file_size))
            magic, base, span = header[:4], 0, file_size
            if magic in FAT_MAGIC:
                endian = ">" if magic[:1] == b"\xca" else "<"
                wide = magic in (b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca")
                field = endian + ("IIQQII" if wide else "IIIII")
                width = struct.calcsize(field)
                count, = struct.unpack_from(endian + "I", header, 4)
                if not 0 < count <= 128:
                    return None
                table = read(8, count * width)
                slices = [r for r in struct.iter_unpack(field, table) if r[0] == target_cpu]
                if len(slices) != 1:
                    return None
                base, span = slices[0][2:4]
                if base < 8 + len(table) or base + span > file_size or span < 28:
                    return None
                header = read(base, min(64, span))
                magic = header[:4]
            if magic not in MACH_MAGIC:
                return None
            endian = MACH_MAGIC[magic]
            cpu, _, filetype, count, size = struct.unpack_from(endian + "IIIII", header, 4)
            if cpu != target_cpu or filetype not in (6, 8) or count > 1024 or size > 65536:
                return None
            wide = magic in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf")
            header_size = 32 if wide else 28
            if header_size + size > span:
                return None
            commands = read(base + header_size, size)
            offset = 0
            types = {0xc: "load", 0x80000018: "weak_load", 0x8000001f: "reexport",
                     0x80000023: "upward_load", 0x20: "lazy_load", 0x8000001c: "rpath", 0xd: "install_name"}
            legacy_targets = {0x24: 1, 0x25: 2, 0x2f: 3, 0x30: 4}
            for _ in range(count):
                cmd, length = struct.unpack_from(endian + "II", commands, offset)
                if length < 8 or length % (8 if wide else 4) or offset + length > size:
                    return None
                if cmd in types:
                    name_offset, = struct.unpack_from(endian + "I", commands, offset + 8)
                    if not (12 if cmd == 0x8000001c else 24) <= name_offset < length:
                        return None
                    begin = offset + name_offset
                    end = commands.find(b"\0", begin, offset + length)
                    if end < 0:
                        return None
                    name = commands[begin:end]
                    if cmd == 0xd:
                        if not 0 < len(name) <= 1024 or any(k == "install_name" for k, _ in attributes):
                            return None
                        attributes.append(("install_name", name))
                    else:
                        add(types[cmd], name)
                elif cmd == 0x32 or cmd in legacy_targets:
                    if cmd == 0x32:
                        if length < 24:
                            return None
                        platform, minimum, sdk, ntools = struct.unpack_from(endian + "IIII", commands, offset + 8)
                        if 24 + 8 * ntools != length:
                            return None
                    else:
                        if length != 16:
                            return None
                        platform = legacy_targets[cmd]
                        minimum, sdk = struct.unpack_from(endian + "II", commands, offset + 8)
                    if sum(k == "build" for k, _ in attributes) >= 8:
                        return None
                    def version(word):
                        return "%d.%d.%d" % (word >> 16, (word >> 8) & 255, word & 255)
                    attributes.append(("build", ("%d:%s:%s" % (platform, version(minimum),
                                                               version(sdk))).encode("ascii")))
                offset += length
            if offset != size:
                return None
        else:
            header = read(0, 64)
            if header[:2] != b"MZ":
                return None
            pe, = struct.unpack_from("<I", header, 60)
            if not 64 <= pe <= 1024 * 1024:
                return None
            coff = read(pe, 24)
            cpu, sections = struct.unpack_from("<HH", coff, 4)
            size, flags = struct.unpack_from("<HH", coff, 20)
            if (coff[:4] != b"PE\0\0" or cpu != target_cpu or not flags & 0x2000
                    or not 0 < sections <= 96 or size > 4096):
                return None
            optional = read(pe + 24, size)
            magic, = struct.unpack_from("<H", optional)
            if magic not in (0x10b, 0x20b):
                return None
            start = 96 if magic == 0x10b else 112
            directory_count, = struct.unpack_from("<I", optional, start - 4)
            if start + directory_count * 8 > size:
                return None
            table = read(pe + 24 + size, 40 * sections)
            ranges = [struct.unpack_from("<IIII", table, i * 40 + 8) for i in range(sections)]

            def span(rva):
                matches = [(raw + rva - va, raw_size - (rva - va))
                           for _, va, raw_size, raw in ranges if va <= rva < va + raw_size]
                if len(matches) != 1:
                    raise ValueError("unmapped or ambiguous PE RVA")
                where, available = matches[0]
                return where, min(available, file_size - where)

            for index, width, kind in ((1, 20, "import"), (13, 32, "delay_import")):
                if directory_count <= index:
                    continue
                rva, length = struct.unpack_from("<II", optional, start + index * 8)
                if not rva and not length:
                    continue
                where, available = span(rva)
                if not width <= length <= min(available, 65536):
                    return None
                # Read each descriptor separately; the directory may also span import tables.
                for n in range(min(length // width, 49)):
                    desc = read(where + n * width, width)
                    if not any(desc):
                        break
                    if index == 13 and struct.unpack_from("<I", desc)[0] != 1:
                        return None  # Legacy VA-based delay descriptors.
                    name_rva, = struct.unpack_from("<I", desc, 12 if index == 1 else 4)
                    at, maximum = span(name_rva)
                    raw = read(at, min(maximum, 1025))
                    end = raw.find(b"\0")
                    if end < 0:
                        return None
                    add(kind, raw[:end])
                else:
                    return None
            if metadata and directory_count:
                export_rva, export_size = struct.unpack_from("<II", optional, start)
                if export_rva or export_size:
                    try:
                        def mapped(rva, size):
                            location, available = span(rva)
                            if size > available:
                                raise ValueError("short PE export table")
                            return read(location, size)

                        def name_at(rva, extra_limit=1025):
                            location, available = span(rva)
                            data = read(location, min(available, extra_limit, 1025))
                            end = data.find(b"\0")
                            if end <= 0:
                                raise ValueError("invalid PE export name")
                            return data[:end]

                        if not export_rva or not 40 <= export_size <= file_size:
                            raise ValueError("invalid PE export directory")
                        header = mapped(export_rva, 40)
                        functions, names, eat, pointers, ordinals = struct.unpack_from("<5I", header, 20)
                        if functions > 16384 or names > 4096:
                            raise ValueError("PE export limit")
                        addresses = mapped(eat, 4 * functions) if functions else b""
                        pointers = mapped(pointers, 4 * names) if names else b""
                        ordinals = mapped(ordinals, 2 * names) if names else b""
                        forwarded = []
                        for i in range(names):
                            ordinal, = struct.unpack_from("<H", ordinals, 2 * i)
                            if ordinal >= functions:
                                raise ValueError("invalid PE export ordinal")
                            address, = struct.unpack_from("<I", addresses, 4 * ordinal)
                            if export_rva <= address < export_rva + export_size:
                                name_rva, = struct.unpack_from("<I", pointers, 4 * i)
                                name = name_at(name_rva)
                                if name.startswith((b"luaopen_", b"luaJIT_BC_")):
                                    if len(forwarded) >= 32:
                                        raise ValueError("PE forwarder limit")
                                    target = name_at(address, export_rva + export_size - address)
                                    forwarded.append(("forward", name + b"\0" + target))
                        attributes.extend(forwarded)
                    except (ValueError, struct.error):
                        attributes.append(("export_limit", b"1"))
        return target_format, (dependencies + attributes if metadata else dependencies)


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
        if op == b"cwd":
            return "directory", os.fsencode(os.getcwd()).hex()
        if op == b"prefix":
            with open_regular(path) as candidate:
                data = candidate.read(64)
            return "prefix", data.hex()
        if op == b"compile":
            return compile_source(path, expected_size, expected_identity,
                                 lua, probe_path, base_env, include_dependencies)
        if op == b"ld-cache":
            if sys.platform == "linux" and os.path.isfile("/sbin/ldconfig"):
                cache = tool_output(["/sbin/ldconfig", "-p"], raw=True, limit=262144)
                if cache is not None:
                    return "bytes", cache.hex()
            return "unknown", "loader cache unavailable"
        if op == b"elf-dynamic" or op == b"elf-symbols":
            tool = "/usr/bin/readelf"
            if sys.platform != "linux" or not os.path.isfile(tool):
                return "unknown", "GNU readelf unavailable"
            if not stat.S_ISREG(os.stat(path).st_mode) or os.stat(path).st_size > LIMIT:
                return "unknown", "not a bounded regular file"
            flag = "--dynamic" if op == b"elf-dynamic" else "--dyn-syms"
            raw_result = tool_output([tool, "--wide", flag, "--", path], raw=True)
            return ("bytes", raw_result.hex()) if raw_result is not None else ("unknown", "readelf unavailable or limited")
        if op == b"native-deps":
            try:
                result = dependency_declarations(path, interpreter, metadata=True)
            except (ValueError, struct.error):
                result = None
            if result is None:
                return "unknown", "dependency declarations unavailable"
            fmt, entries = result
            return "deps", fmt + "|" + ",".join(kind + ":" + name.hex() for kind, name in entries)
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
        dependency_graph=False, dependency_graph_depth=None, native_dependencies=False):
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
    if native_dependencies:
        command.append("--native-dependencies")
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
                line_limit = {b"ld-cache": 524296, b"elf-dynamic": 131080,
                              b"elf-symbols": 131080, b"native-deps": 131080}.get(operation, 16384)
                if len(response) > line_limit:
                    response = b"unknown response-too-large\n"
                child.stdin.write(response)
                child.stdin.flush()
            return child.wait()
        finally:
            if child.poll() is None:
                child.kill()


class ObservationError(ValueError):
    """A diagnostic safe to print without including runtime output."""


DEFAULT_MEMORY_MIB = 512
LINUX_LIMIT_EXEC = """\
import os, resource, sys
try:
    ceiling = int(sys.argv[1]) * 1024 * 1024
    soft, hard = resource.getrlimit(resource.RLIMIT_AS)
    ceiling = min([ceiling] + [n for n in (soft, hard) if n != resource.RLIM_INFINITY])
    resource.setrlimit(resource.RLIMIT_AS, (ceiling, ceiling))
    os.execv(sys.argv[2], sys.argv[2:])
except (OSError, ValueError):
    sys.exit(2)
"""


def supervised(command, env, timeout, stdout_limit=65536, memory_mib=None):
    """Bound pipe reads and supervise the job or process group through cleanup."""
    import selectors

    limit = DEFAULT_MEMORY_MIB if memory_mib is None else memory_mib
    if not 64 <= limit <= 2048:
        raise ObservationError("--memory-mib must be between 64 and 2048")
    if os.name == "nt":
        import runpy
        path = Path(__file__).with_name("windows_job.py")
        if sys.getwindowsversion().major < 10 or not path.is_file():
            raise ObservationError("supervised execution needs Windows 10+ and the installed job helper")
        try:
            helper = runpy.run_path(str(path))
        except (OSError, ImportError) as exc:
            raise ObservationError("the Windows job supervisor is unavailable") from exc
        try:
            return helper["run"](command, env, timeout, stdout_limit, limit)
        except helper["JobError"] as exc:
            raise ObservationError(str(exc)) from exc
    if os.name != "posix":
        raise ObservationError("this platform has no supported process supervisor")
    if sys.platform.startswith("linux"):
        command = [sys.executable, "-I", "-S", "-c", LINUX_LIMIT_EXEC, str(limit), *command]
    elif memory_mib is not None:
        raise ObservationError("--memory-mib requires Linux address-space limits")
    captured = [bytearray(), bytearray()]
    with subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          start_new_session=True) as child:
        try:
            with selectors.DefaultSelector() as selector:
                for index, stream in enumerate((child.stdout, child.stderr)):
                    os.set_blocking(stream.fileno(), False)
                    selector.register(stream, selectors.EVENT_READ, index)
                deadline = time.monotonic() + timeout
                while selector.get_map() or child.poll() is None:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise ObservationError("operation exceeded its time limit")
                    if not selector.get_map():
                        try:
                            child.wait(timeout=remaining)
                        except subprocess.TimeoutExpired as exc:
                            raise ObservationError("operation exceeded its time limit") from exc
                        break
                    for key, _ in selector.select(remaining):
                        chunk = os.read(key.fd, 32768)
                        if not chunk:
                            selector.unregister(key.fileobj)
                            continue
                        target = captured[key.data]
                        if len(target) + len(chunk) > (65536 if key.data else stdout_limit):
                            raise ObservationError("operation exceeded its output limit")
                        target.extend(chunk)
        finally:
            terminate_process_group(child)
            child.wait()
    return child.returncode, bytes(captured[0])


def observe(args, root):
    mode = args.observation
    startup = args.startup
    if startup is not None:
        if mode == "doctor":
            raise ObservationError("--doctor never runs a startup file")
        if not startup.is_file():
            raise ObservationError("--startup must name a trusted regular Lua file")
    env = {k: v for k, v in os.environ.items() if not is_lua_init_name(k)}
    runtime_dir = root / "share" / "require-lens"
    if not (runtime_dir / "observed.lua").is_file():
        runtime_dir = root / "src"
    if not all((runtime_dir / f).is_file() for f in ("observed.lua", "diagnostics.lua")):
        raise ObservationError("the observation scripts are missing")
    rocks_adapter = (root / "examples/adapters/luarocks_loader.lua" if runtime_dir == root / "src"
                     else runtime_dir / "luarocks-loader.lua")
    with tempfile.TemporaryDirectory(prefix="require-lens-") as tmp:
        output = Path(tmp) / "report.json"
        cmd = [str(args.lua), "--", str(runtime_dir / "observed.lua"),
               str(runtime_dir / "diagnostics.lua"), mode,
               str(startup.absolute()) if startup else "", args.module or "",
               "yes" if args.redact else "no", os.getcwd(), str(output), str(rocks_adapter)]
        status, _ = supervised(cmd, env, args.timeout or 5, memory_mib=args.memory_mib)
        if status == 21:
            raise ObservationError("trusted startup file did not finish successfully")
        if status == 24:
            raise ObservationError("LuaRocks searcher identity could not be verified or restored; "
                                   "use --probe-searchers or inspect the LuaRocks loader in the application")
        if status != 0 or not output.is_file():
            raise ObservationError("runtime did not produce a complete observation")
        report = load_report(read_snapshot(output))
    if mode in ("snapshot", "doctor"):
        if (not isinstance(report, dict) or report.get("schema_version") != 2
                or report.get("observation") != "cooperative-live"):
            raise ObservationError("runtime produced an invalid snapshot")
        if mode == "doctor":
            package = report["package"]
            searchers = package.get("searchers", {})
            identity = report["runtime"].get("implementation", "unknown")
            version_ok = report["runtime"].get("version") in {"Lua 5.%d" % n for n in range(1, 6)}
            if identity.startswith("LuaJIT "):
                version_ok = version_ok and bool(re.match(r"LuaJIT 2\.1(?:[. -]|$)", identity))
            supported = (version_ok and package["available"] and package.get("path_type") == "string"
                         and package.get("cpath_type") == "string" and searchers.get("length", 0) > 0)
            report = {"operation": mode, "schema_version": 1,
                      "outcome": "available" if supported else "incomplete",
                      "runtime": "<runtime>" if args.redact else identity,
                      "redacted": args.redact,
                      "searcher_slots": searchers.get("length", 0),
                      "path_type": package.get("path_type", "nil"),
                      "cpath_type": package.get("cpath_type", "nil"),
                      "suppressed_init_count": len(os.environ) - len(env)}
    elif (not isinstance(report, dict) or report.get("schema_version") != 1
          or report.get("operation") != mode or report.get("module") != (
              "<module>" if args.redact else args.module)):
        raise ObservationError("runtime produced an invalid observation")
    if args.format == "json":
        write_json(report)
    elif mode == "snapshot":
        package = report["package"]
        print("Snapshot: %d reachable searcher slots, %d loaded names, %d preload names." % (
            package.get("searchers", {}).get("length", 0), len(package.get("loaded", [])),
            len(package.get("preload", []))))
        print("Use --format json to save a comparable snapshot.")
    elif mode == "doctor":
        name = json.dumps(report["runtime"], ensure_ascii=True)[1:-1]
        print("Runtime: %s; %d reachable searcher slots." % (name, report["searcher_slots"]))
        print("package.path: %s; package.cpath: %s; suppressed init hooks: %d." % (
            report["path_type"], report["cpath_type"], report["suppressed_init_count"]))
    else:
        print("%s: %s (%s)" % (mode, report["module"], report["outcome"]))
        if mode == "probe-searchers":
            for entry in report["searchers"]:
                print("  searcher %d: %s" % (entry["index"], entry["outcome"]))
        else:
            for entry in report["events"]:
                slot = "searcher %d, " % entry["searcher"] if "searcher" in entry else ""
                print("  %d. %s (%sdepth %d)" % (
                    entry["sequence"], entry["kind"], slot, entry["depth"]))
            if report["truncated"]:
                print("Trace coverage is incomplete.")
    if mode == "snapshot":
        return 3 if report["limits"]["truncated"] else 0
    if report["outcome"] in ("not-found", "raised", "searcher-error"):
        return 1
    if report["outcome"] in ("incomplete", "uncertain") or report.get("truncated"):
        return 3
    return 0


def load_report(data):
    def reject(_):
        raise ObservationError("runtime produced invalid JSON")

    try:
        report = json.loads(data.decode("utf-8"), parse_constant=reject)
    except (UnicodeError, ValueError, RecursionError) as exc:
        raise ObservationError("runtime produced invalid JSON") from exc
    if not isinstance(report, dict):
        raise ObservationError("runtime produced an invalid report")
    return report


def write_json(report, limit=SNAPSHOT_LIMIT):
    output = json.dumps(report, ensure_ascii=True, sort_keys=True, allow_nan=False,
                        separators=(",", ":"))
    if len(output) + 1 > limit:
        raise ObservationError("serialized report exceeded its output limit")
    sys.stdout.buffer.write(output.encode("ascii") + b"\n")


def batch(args):
    if not 1 <= len(args.modules) <= 16:
        raise ObservationError("--modules accepts between one and 16 module names")
    for name in args.modules:
        if not valid_module(name):
            raise ObservationError("invalid module name in --modules")
    # Each name gets a fresh stock state; results are not a shared require chain.
    script = Path(__file__).resolve()
    entry = ([str(script.with_name("require-lens"))] if os.name == "posix" and os.getenv("REQUIRE_LENS_SHELL_BATCH") == "1"
             else [sys.executable, "-I", "-S", str(script)])
    argv = entry + ["--lua", str(args.lua), "--format", "json"]
    for flag in ("redact", "source_dependencies", "dependency_graph"):
        if getattr(args, flag, False):
            argv.append("--" + flag.replace("_", "-"))
    if args.dependency_graph_depth is not None:
        argv.extend(["--dependency-graph-depth", str(args.dependency_graph_depth)])
    reports, total = [], 0
    for name in args.modules:
        code, output = supervised(argv + ["--", name], os.environ,
                                  args.timeout or 10, min(8 * 1024**2, 16 * 1024**2 - total),
                                  memory_mib=args.memory_mib)
        if code not in (0, 1, 3):
            raise ObservationError("a static inspection did not produce a report")
        total += len(output)
        item = load_report(output)
        version, reported = item.get("schema_version"), item.get("module")
        name_ok = reported == name
        if args.redact and version in (2, 3, 4):
            name_ok = isinstance(reported, str) and re.fullmatch(r"__rl_redacted_module_+[1-9][0-9]*", reported)
        if (version not in (1, 2, 3, 4) or not name_ok
                or (item.get("redacted") is True) != args.redact
                or {0: "located", 1: "blocked", 3: "uncertain"}[code] != item.get("outcome")):
            raise ObservationError("static inspection returned an invalid report")
        reports.append({"exit_code": code, "report": item})
    if args.format == "json":
        write_json({"schema_version": 1, "operation": "inspect-modules", "results": reports},
                   limit=16 * 1024**2)
    else:
        for item in reports:
            report = item["report"]
            print("%s: %s" % (report["module"], report["outcome"]))
    return max(item["exit_code"] for item in reports)


def with_cancellation(action, *args):
    if os.name not in ("posix", "nt"):
        raise ObservationError("this platform has no supported process supervisor")

    def cancel(signum, _):
        raise SystemExit(128 + signum)

    saved = {}
    try:
        for sig in ((signal.SIGTERM, signal.SIGBREAK) if os.name == "nt" else (signal.SIGTERM, signal.SIGHUP)):
            saved[sig] = signal.signal(sig, cancel)
        try:
            return action(*args)
        except KeyboardInterrupt:
            raise SystemExit(130) from None
    finally:
        for sig, previous in saved.items():
            signal.signal(sig, previous)


def valid_module(name):
    return bool(re.fullmatch(r"[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*", name)) and len(name) <= 255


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
    parser.add_argument("--format", choices=("text", "json"))
    parser.add_argument("--redact", action="store_true",
                        help="redact paths and recognized secret values before rendering")
    parser.add_argument("--native-dependencies", action="store_true",
                        help="inspect native dependency candidates without loading them")
    parser.add_argument("--source-dependencies", action="store_true",
                        help="list literal require calls in the selected source file")
    parser.add_argument("--dependency-graph", action="store_true",
                        help="resolve direct literal calls from the selected source")
    parser.add_argument("--dependency-graph-depth", choices=("1", "2", "3"),
                        help="emit a recursive graph (schema v4), bounded to depth 1-3")
    parser.add_argument("--compare-snapshots", nargs=2,
                        metavar=("LEFT.json", "RIGHT.json"),
                        help="compare two saved, bounded cooperative snapshot files")
    observed = parser.add_mutually_exclusive_group()
    for name, help_text in (
        ("snapshot", "export a cooperative snapshot (JSON by default)"),
        ("doctor", "check fresh public runtime and package state"),
        ("probe-searchers", "call searchers without calling the returned loader"),
        ("trace-load", "run require and trace searchers and loaders"),
    ):
        observed.add_argument("--" + name, dest="observation", action="store_const",
                              const=name, help=help_text)
    parser.add_argument("--startup", type=Path, help="trusted Lua file to run before observation")
    parser.add_argument("--memory-mib", type=int, metavar="MIB",
                        help="Linux address-space or Windows job memory limit (64-2048 MiB; default 512)")
    parser.add_argument("--timeout", type=int, metavar="SECONDS",
                        help="observation/batch time limit per process (1-30 seconds)")
    parser.add_argument("--modules", nargs="+", metavar="NAME",
                        help="inspect up to 16 modules in independent static processes")
    parser.add_argument("module", nargs="?")
    args = parser.parse_args()
    if not args.lua.is_absolute() or not args.lua.is_file():
        parser.error("--lua must be an absolute path to a trusted standalone Lua executable")
    args.format = args.format or ("json" if args.observation == "snapshot" else "text")
    if args.memory_mib is not None and not 64 <= args.memory_mib <= 2048:
        parser.error("--memory-mib must be between 64 and 2048")
    if args.timeout is not None and not 1 <= args.timeout <= 30:
        parser.error("--timeout must be between 1 and 30 seconds")
    if args.observation or args.modules is not None:
        if args.compare_snapshots is not None or (args.observation and args.modules is not None):
            parser.error("select a single operation")
        if args.modules is not None and (args.startup is not None or args.module is not None
                                         or args.native_dependencies):
            parser.error("--modules accepts only module-resolution options, not native reports or startup")
        if args.observation:
            if (args.source_dependencies or args.dependency_graph or args.dependency_graph_depth
                    or args.native_dependencies):
                parser.error("static inspection options cannot be used with an observation")
            needs_module = args.observation in ("probe-searchers", "trace-load")
            if needs_module != (args.module is not None) or (args.module is not None and not valid_module(args.module)):
                parser.error("provide one valid module for a probe/load trace, none for snapshot/doctor")
        try:
            return (with_cancellation(observe, args, root) if args.observation
                    else with_cancellation(batch, args))
        except (OSError, subprocess.SubprocessError, UnicodeError) as exc:
            parser.error("operation failed (filesystem/process error %s)" % getattr(exc, "errno", "unknown"))
        except ObservationError as exc:
            parser.error("operation failed: " + str(exc))
        except (ValueError, KeyError, TypeError, RecursionError):
            parser.error("runtime produced an invalid or incomplete report")
    if args.startup is not None or args.timeout is not None or args.memory_mib is not None:
        parser.error("--startup, --timeout and --memory-mib require an explicit observation or batch")
    if args.compare_snapshots is not None:
        if (args.module is not None or args.native_dependencies or args.source_dependencies or args.dependency_graph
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
                   args.dependency_graph_depth, args.native_dependencies)
    except (OSError, ValueError) as exc:
        parser.error(f"could not run diagnosis: {exc}")


if __name__ == "__main__":
    sys.exit(main())
