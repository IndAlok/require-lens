"""Check published binary formats without importing or executing the images."""
import argparse
import hashlib
import importlib.util
import io
from pathlib import Path
import re
import subprocess
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[2]
# Two slices in the universal wheel, four single-architecture wheels.
CASES = (
    ("lupa-2.5-cp312-cp312-macosx_11_0_universal2.whl",
     "ec223da758c920f2e2b20e934a7761e233ad24121e6bba4708b7d3aafff9a513",
     "81/96/2ff21f67532c3a2b4e15e6c108a589af26a111d9f58bee192b5cead3ad22", "Mach-O", (0x1000007, 0x100000c)),
    ("lupa-2.8-cp312-cp312-win_amd64.whl",
     "281bedc5deb92d31e649a3552edd662449365a635904fa4d5cb4509c7245e34e",
     "0c/27/05f950d15b8ab120b39c43588b438ff3ace70c1b1b0225a960393a497483", "PE", (0x8664,)),
    ("lupa-2.8-cp312-abi3-win_arm64.whl",
     "1628371c6592a6d5650497a9e31fb2bb3a7e9883c1f301d1111265e484045af9",
     "d8/29/11a2cdd612b6f55e506292dfb6ba343216e80a693e7fe3f876ef204ce9c6", "PE", (0xaa64,)),
    ("lupa-2.8-cp312-cp312-manylinux2014_aarch64.manylinux_2_17_aarch64.manylinux_2_28_aarch64.whl",
     "27044f3363047f946b3d3aab9157cbd172b3538ada9ec1baef43432bf7d03a78",
     "ab/43/45589901b7d1a0e3a9d91d19a311fb6a56924e8571536c3f2212160fd953", "ELF", (183,)),
    ("lupa-2.8-cp312-cp312-manylinux2014_x86_64.manylinux_2_17_x86_64.manylinux_2_28_x86_64.whl",
     "8cf4f064a0e5531afce2d7d750120c10c10f9529139af6ca6150d13151034398",
     "a1/ac/4ade7d15ff5c61758d7943ac6f0a496bf1cc65b6c09f842b52a0702e664c", "ELF", (62,)),
)
ELF_CHECK = """
package.path = arg[1] .. "/src/?.lua"
local elf = require("elf")
local f = assert(io.open(arg[2], "rb")); local id = elf.identify(f:read(20)); f:close()
assert(id.kind == "ok" and id.e_machine == tonumber(arg[3]) and id.e_type == elf.ET_DYN)
local r = elf.parse_dynamic({ok=true, output=io.stdin:read("*a")})
assert(r.ok and r.has_dynamic)
for _, name in ipairs(r.needed) do print(name) end
"""


def check(launcher, image, fmt, cpu, lua, helper):
    identity = launcher.identity(image, cpu)
    if fmt == "ELF":
        assert identity == ("ELF", (2, 1, cpu), 3), identity
        data = subprocess.check_output(["readelf", "--wide", "--dynamic", "--", image], timeout=10)
        result = subprocess.run([lua, "--", helper, ROOT, image, str(cpu)], input=data,
                                capture_output=True, check=True, timeout=10)
        assert b"libc.so.6" in result.stdout.splitlines()
        assert result.stdout.splitlines() == re.findall(rb"\(NEEDED\).*?\[([^\n\]]+)\]", data)
    else:
        assert identity[:2] == (fmt, cpu), identity
        kind, entries = launcher.dependency_declarations(image, identity, metadata=True)
        assert kind == fmt
        if fmt == "Mach-O":
            assert ("load", b"/usr/lib/libSystem.B.dylib") in entries
            assert any(k == "build" and v.startswith(b"1:") for k, v in entries)
        else:
            imports = {v.lower() for k, v in entries if k == "import"}
            assert b"kernel32.dll" in imports and any(v.startswith(b"python3") for v in imports)
            if cpu == 0x8664:
                data = subprocess.check_output(["objdump", "-p", image], timeout=10)
                other = {v.lower() for v in re.findall(rb"DLL Name: (\S+)", data)}
                assert imports == other, (imports, other)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lua", required=True, type=Path, help="trusted standalone Lua executable")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--wheel-dir", type=Path, help="read the pinned wheels offline")
    source.add_argument("--fetch", action="store_true", help="download hash-pinned wheels from PyPI")
    args = parser.parse_args()
    spec = importlib.util.spec_from_file_location("require_lens", ROOT / "bin/require-lens.py")
    launcher = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(launcher)
    with tempfile.TemporaryDirectory() as tmp:
        helper = Path(tmp) / "elf-check.lua"
        helper.write_text(ELF_CHECK)
        for name, digest, directory, fmt, cpus in CASES:
            if args.fetch:
                with urllib.request.urlopen("https://files.pythonhosted.org/packages/" + directory + "/" + name,
                                            timeout=30) as response:
                    data = response.read(3 * 1024 * 1024)
            else:
                with (args.wheel_dir / name).open("rb") as f:
                    data = f.read(3 * 1024 * 1024)
            assert hashlib.sha256(data).hexdigest() == digest, name
            with zipfile.ZipFile(io.BytesIO(data)) as archive:
                entry, = [x for x in archive.namelist() if x.startswith("lupa/lua54.")
                          and x.endswith((".so", ".pyd"))]
                image = Path(tmp) / "image"
                image.write_bytes(archive.read(entry))
                for cpu in cpus:
                    check(launcher, image, fmt, cpu, args.lua.resolve(), helper)
                    print("%s %s (machine 0x%x): verified" % (name, entry, cpu), flush=True)


if __name__ == "__main__":
    main()
