import os
import shutil
import stat
import subprocess
from pathlib import Path
from elf_fixtures import header
from rl_harness import build_c_module, findings, lens, parse_json_report

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def make_tools(directory: Path, mode: str) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    stat_link = directory / "stat"
    if not stat_link.exists():
        os.symlink("/usr/bin/stat", stat_link)
    readelf = directory / "readelf"
    readelf.write_text(f"""#!/usr/bin/python3
import os, sys
if '--version' in sys.argv:
    print('GNU readelf (GNU Binutils) 2.44')
    raise SystemExit(0)
mode = os.environ.get('RL_READELF_MODE', 'real')
if mode == 'malformed':
    print('this is not a symbol table')
    raise SystemExit(0)
if mode == 'fail':
    sys.stderr.write('readelf: Error: synthetic failure\\n')
    raise SystemExit(1)
if mode == 'huge':
    sys.stdout.write('x' * 2200000)
    raise SystemExit(0)
os.execv('/usr/bin/readelf', ['/usr/bin/readelf'] + sys.argv[1:])
""")
    readelf.chmod(0o755)


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty_path = str(tmp / "empty/?.lua")

    stripped = tmp / "stripped" / "demo" / "core.so"
    build_c_module(version, FIXTURES / "demo_core.c", stripped)
    subprocess.run(["strip", "--strip-all", str(stripped)], check=True)
    proc = lens(version, "demo.core", lua_path=empty_path,
                cpath=str(stripped.parent.parent / "?.so"), cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert "C_FILE" in findings(report)
    subcases.append({"id": "R12.a", "status": "pass", "detail": "stripped object"})

    no_dynsym = tmp / "nodyn" / "nodyn.so"
    no_dynsym.parent.mkdir(parents=True)
    no_dynsym.write_bytes(header())
    proc = lens(version, "nodyn", lua_path=empty_path,
                cpath=str(no_dynsym.parent / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert "INSPECTION_LIMIT" in findings(report)
    subcases.append({"id": "R12.b", "status": "pass", "detail": "no dynamic symbols"})

    protected = tmp / "protected" / "demo.so"
    build_c_module(version, FIXTURES / "protected_entry.c", protected)
    proc = lens(version, "demo", lua_path=empty_path,
                cpath=str(protected.parent / "?.so"), cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert "C_FILE" in findings(report)
    subcases.append({"id": "R12.c", "status": "pass", "detail": "protected visibility"})

    versioned = tmp / "versioned" / "demo.so"
    version_map = tmp / "versioned" / "map.txt"
    version_map.parent.mkdir(parents=True)
    version_map.write_text("V1 { global: luaopen_demo; local: *; };\n")
    build_c_module(version, FIXTURES / "versioned_entry.c", versioned,
                   ldflags=[f"-Wl,--version-script={version_map}"])
    proc = lens(version, "demo", lua_path=empty_path,
                cpath=str(versioned.parent / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert "ENTRY_UNCONFIRMED" in findings(report)
    subcases.append({"id": "R12.d", "status": "pass", "detail": "versioned symbol"})

    tools = tmp / "tools"
    make_tools(tools, "real")
    native = tmp / "native" / "demo" / "core.so"
    build_c_module(version, FIXTURES / "demo_core.c", native)
    for mode, case_id in (("malformed", "R12.e"), ("fail", "R12.f"), ("huge", "R12.g")):
        proc = lens(version, "demo.core", lua_path=empty_path,
                    cpath=str(native.parent.parent / "?.so"), cwd=tmp,
                    env_extra={"REQUIRE_LENS_TOOL_PATH": str(tools),
                               "RL_READELF_MODE": mode})
        assert proc.returncode == 3, (mode, proc.returncode, proc.stderr.decode())
        report = parse_json_report(proc)
        assert "INSPECTION_LIMIT" in findings(report)
        subcases.append({"id": case_id, "status": "pass",
                         "detail": f"readelf {mode}"})

    empty_tools = tmp / "empty-tools"
    empty_tools.mkdir()
    proc = lens(version, "demo.core", lua_path=empty_path,
                cpath=str(native.parent.parent / "?.so"), cwd=tmp,
                env_extra={"REQUIRE_LENS_TOOL_PATH": str(empty_tools)})
    assert proc.returncode == 2
    assert proc.stdout == b""
    assert b"GNU stat" in proc.stderr and b"coreutils" in proc.stderr
    subcases.append({"id": "R12.h", "status": "pass", "detail": "missing utility"})
