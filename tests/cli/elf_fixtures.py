"""Synthetic and patched ELF fixtures for R09. Synthetic files are labeled."""
from __future__ import annotations

import struct
import subprocess
from pathlib import Path

from rl_harness import REPO


def header(class_: int = 2, enc: int = 1, ident_version: int = 1,
           e_type: int = 3, machine: int = 62) -> bytes:
    endian = "<" if enc == 1 else ">"
    ident = b"\x7fELF" + bytes((class_, enc, ident_version, 0)) + b"\x00" * 8
    return ident + struct.pack(endian + "HH", e_type, machine)


def build_all(directory: Path) -> dict[str, Path]:
    directory.mkdir(parents=True, exist_ok=True)
    fixtures = {
        "synthetic-elf32-be.so": header(1, 2, 1, 3, 3),
        "synthetic-x86-64-be.so": header(2, 2, 1, 3, 62),
        "synthetic-aarch64-le.so": header(2, 1, 1, 3, 183),
        "synthetic-not-elf.so": b"this is not an ELF object\n",
        "synthetic-truncated.so": b"\x7fELF\x02\x01",
        "synthetic-bad-class.so": header(3, 1, 1, 3, 62),
        "synthetic-bad-encoding.so": header(2, 3, 1, 3, 62),
        "synthetic-bad-ident-version.so": header(2, 1, 2, 3, 62),
        "synthetic-et-exec.so": header(2, 1, 1, 2, 62),
        "synthetic-et-rel.so": header(2, 1, 1, 1, 62),
    }
    paths = {}
    for name, data in fixtures.items():
        path = directory / name
        path.write_bytes(data)
        paths[name] = path
    fixtures = paths

    # A real shared object with its machine field patched to AArch64. The file
    # is labeled synthetic because its header was modified, but it is complete
    # enough for an independent `readelf -h` check.
    src = directory / "machine-patch.c"
    src.write_text("int luaopen_machine(void *L) { (void)L; return 0; }\n")
    full = directory / "synthetic-aarch64-full.so"
    subprocess.run(["gcc", "-shared", "-fPIC", str(src), "-o", str(full)], check=True)
    data = bytearray(full.read_bytes())
    struct.pack_into("<H", data, 18, 183)
    full.write_bytes(data)
    fixtures[full.name] = full
    return fixtures


def readelf_machine(path: Path) -> str:
    proc = subprocess.run(["readelf", "-h", str(path)], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=False)
    assert proc.returncode == 0, proc.stderr.decode("utf-8", "replace")
    return proc.stdout.decode("utf-8", "replace")
