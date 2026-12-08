#!/usr/bin/env python3
"""Portable Require Lens launcher for Python 3.9+ and a trusted stock Lua."""

import argparse
import errno
import os
from pathlib import Path, PureWindowsPath
import re
import stat
import struct
import subprocess
import threading
import sys

LIMIT = 64 * 1024 * 1024
MACH_MAGIC = {
    b"\xce\xfa\xed\xfe": "<", b"\xcf\xfa\xed\xfe": "<",
    b"\xfe\xed\xfa\xce": ">", b"\xfe\xed\xfa\xcf": ">",
}
FAT_MAGIC = {b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
             b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}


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
                exports = re.findall(r"(?m)^.*\(__TEXT,__text\) external _(luaopen_\w+)(?:\s|$)", output)
                imports = re.findall(r"(?m)^.*\(undefined\) external _(lua_\w+)(?:\s|$)", output)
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
        return "regular", str(os.fstat(candidate.fileno()).st_size)


def respond(op, raw, interpreter):
    try:
        path = raw.decode("mbcs") if os.name == "nt" else os.fsdecode(raw)
        if os.name == "nt":
            windows_path = PureWindowsPath(path)
            if windows_path.is_reserved() or path.replace("/", "\\").startswith(("\\\\",)):
                return "unknown", "Windows device and UNC paths are outside portable inspection."
        if op == b"stat":
            return classify(path)
        if op == b"native":
            return inspect_native(path, interpreter)
        return "unknown", "unrecognized inspection request."
    except OSError as exc:
        if op == b"stat" and exc.errno in (errno.ENOENT, errno.ENOTDIR):
            return "missing", ""
        return "unknown", f"filesystem inspection failed (error {exc.errno})."
    except UnicodeError:
        return "unknown", "path cannot be represented in the Windows ANSI code page."


def run(lua, bundle, output_format, module):
    env = os.environ.copy()
    suppressed = []
    for name in sorted(env):
        if re.fullmatch(r"LUA_INIT(?:_5_[0-9])?", name):
            suppressed.append(name)
            del env[name]
    command = [str(lua), "--", str(bundle), "--rl-portable",
               "--rl-suppressed=" + ",".join(suppressed),
               "--lua", str(lua), "--format", output_format, "--", module]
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
                _, operation, encoded = line.rstrip(b"\r\n").split(b" ", 2)
                status, detail = respond(operation, bytes.fromhex(encoded.decode("ascii")), interpreter)
                child.stdin.write(f"{status} {detail}\n".encode("ascii"))
                child.stdin.flush()
            return child.wait()
        finally:
            if child.poll() is None:
                child.kill()


def main():
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(
        prog="require-lens",
        description="Inspect module resolution in a trusted standalone PUC Lua process.",
        allow_abbrev=False,
    )
    parser.add_argument("--version", action="version",
                        version="require-lens " + (root / "VERSION").read_text().strip())
    parser.add_argument("--lua", type=Path, required=True)
    parser.add_argument("--format", choices=("text", "json"), default="text")
    parser.add_argument("module")
    args = parser.parse_args()
    if not args.lua.is_absolute() or not args.lua.is_file():
        parser.error("--lua must be an absolute path to a trusted standalone Lua executable")
    if not re.fullmatch(r"[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*", args.module) or len(args.module) > 255:
        parser.error("invalid module name")
    bundle = root / "share" / "require-lens" / "require-lens.lua"
    if not bundle.is_file():
        bundle = root / "build" / "require-lens.lua"
    if not bundle.is_file():
        parser.error("bundle missing; build it with tools/bundle.lua or use a release archive")
    try:
        return run(args.lua, bundle, args.format, args.module)
    except (OSError, ValueError) as exc:
        parser.error(f"could not run diagnosis: {exc}")


if __name__ == "__main__":
    sys.exit(main())
