import os
import shutil
import stat
import subprocess
import time
from pathlib import Path
from elf_fixtures import header
from rl_harness import build_c_module, findings, lens, oracle, parse_json_report

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def make_tools(directory: Path, mode: str) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    stat_link = directory / "stat"
    if not stat_link.exists():
        os.symlink("/usr/bin/stat", stat_link)
    timeout_link = directory / "timeout"
    if not timeout_link.exists():
        os.symlink("/usr/bin/timeout", timeout_link)
    head_link = directory / "head"
    if not head_link.exists():
        os.symlink("/usr/bin/head", head_link)
    readelf = directory / "readelf"
    readelf.write_text(f"""#!/usr/bin/python3
import os, sys
import time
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
if mode == 'hang':
    with open(os.environ['RL_HANG_PID_FILE'], 'w') as handle:
        handle.write(str(os.getpid()))
    time.sleep(30)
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

    dependency_dir = tmp / "dependency" / "deps"
    dependency_dir.mkdir(parents=True)
    dependency_source = tmp / "dependency" / "dep.c"
    dependency_source.write_text("int lens_dependency(void) { return 9; }\n")
    dependency_library = dependency_dir / "liblensdep.so"
    subprocess.run(["gcc", "-shared", "-fPIC", str(dependency_source),
                    "-Wl,-soname,liblensdep.so", "-o", str(dependency_library)],
                   check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    module_source = tmp / "dependency" / "module.c"
    module_source.write_text(
        '#include "lua.h"\n'
        'extern int lens_dependency(void);\n'
        'int luaopen_demo(lua_State *L) {\n'
        '  lua_newtable(L); lua_pushinteger(L, lens_dependency());\n'
        '  lua_setfield(L, -2, "value"); return 1;\n'
        '}\n')
    dependency_module = tmp / "dependency" / "demo.so"
    build_c_module(version, module_source, dependency_module, ldflags=[
        "-L", str(dependency_dir), "-Wl,--no-as-needed", "-llensdep",
        "-Wl,-rpath,$ORIGIN/deps:/home/lens-private-unique/private-libs",
    ])
    dynamic = subprocess.run(["readelf", "--wide", "--dynamic", "--",
                              str(dependency_module)], check=True,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    dynamic_output = dynamic.stdout.decode("utf-8", "replace")
    assert "Shared library: [liblensdep.so]" in dynamic_output
    assert "Library runpath: [$ORIGIN/deps:/home/lens-private-unique/private-libs]" \
        in dynamic_output
    cpath = str(dependency_module.parent / "?.so")
    oracle_proc = oracle(version, 'assert(require("demo").value == 9)', cwd=tmp,
                         env_extra={"LUA_PATH": empty_path, "LUA_CPATH": cpath})
    assert oracle_proc.returncode == 0, oracle_proc.stderr.decode("utf-8", "replace")
    proc = lens(version, "demo", lua_path=empty_path, cpath=cpath, cwd=tmp,
                fmt="json")
    assert proc.returncode == 0, proc.stderr.decode("utf-8", "replace")
    report = parse_json_report(proc)
    dependency_evidence = findings(report)["C_FILE"]["evidence"]
    assert "DT_NEEDED" in dependency_evidence
    assert "liblensdep.so" in dependency_evidence
    assert "DT_RUNPATH" in dependency_evidence
    assert "$ORIGIN/deps" in dependency_evidence
    assert "Embedded provider candidates (DT_RUNPATH, static only)" in dependency_evidence
    assert (f"{dependency_library}: readable regular candidate; not loaded or selected"
            in dependency_evidence)
    assert "Environment paths" in dependency_evidence
    assert "transitive dependencies were not checked" in dependency_evidence
    assert report["outcome"] == "located"
    subcases.append({"id": "R12.k", "status": "pass",
                     "detail": "DT_NEEDED and embedded provider candidates without load claims"})

    hidden_dependency = dependency_dir / "liblensdep-hidden.so"
    os.replace(dependency_library, hidden_dependency)
    try:
        missing_proc = lens(version, "demo", lua_path=empty_path, cpath=cpath,
                            cwd=tmp, fmt="json")
        assert missing_proc.returncode == 0, missing_proc.stderr.decode("utf-8", "replace")
        missing_report = parse_json_report(missing_proc)
        missing_evidence = findings(missing_report)["C_FILE"]["evidence"]
        assert (f"{dependency_library}: not present at inspection time"
                in missing_evidence), missing_evidence
        assert "loader-cache/default/hwcaps" in missing_evidence
        assert missing_report["outcome"] == "located"
        failed_oracle = oracle(version, 'require("demo")', cwd=tmp,
                               env_extra={"LUA_PATH": empty_path, "LUA_CPATH": cpath})
        assert failed_oracle.returncode != 0
        assert b"liblensdep.so" in failed_oracle.stderr + failed_oracle.stdout
    finally:
        os.replace(hidden_dependency, dependency_library)
    subcases.append({"id": "R12.n", "status": "pass",
                     "detail": "missing embedded provider is reported without claiming global absence"})

    empty_runpath_dir = tmp / "empty-runpath"
    empty_runpath_dir.mkdir()
    shutil.copy2(dependency_library, empty_runpath_dir / "liblensdep.so")
    empty_runpath_module = empty_runpath_dir / "demo.so"
    build_c_module(version, module_source, empty_runpath_module, ldflags=[
        "-L", str(empty_runpath_dir), "-Wl,--no-as-needed", "-llensdep", "-Wl,-rpath,",
    ])
    empty_dynamic = subprocess.run(["readelf", "--wide", "--dynamic", "--",
                                    str(empty_runpath_module)], check=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert b"Library runpath: []" in empty_dynamic.stdout
    empty_cpath = str(empty_runpath_dir / "?.so")
    empty_report_proc = lens(version, "demo", lua_path=empty_path, cpath=empty_cpath,
                             cwd=empty_runpath_dir, fmt="json")
    assert empty_report_proc.returncode == 0, empty_report_proc.stderr.decode()
    empty_report = parse_json_report(empty_report_proc)
    empty_evidence = findings(empty_report)["C_FILE"]["evidence"]
    assert "empty embedded path tag was omitted" in empty_evidence, empty_evidence
    assert f"{empty_runpath_dir / 'liblensdep.so'}:" not in empty_evidence
    assert empty_report["outcome"] == "located"
    empty_oracle = oracle(version, 'require("demo")', cwd=empty_runpath_dir,
                          env_extra={"LUA_PATH": empty_path, "LUA_CPATH": empty_cpath})
    assert empty_oracle.returncode != 0
    assert b"liblensdep.so" in empty_oracle.stderr + empty_oracle.stdout
    subcases.append({"id": "R12.o", "status": "pass",
                     "detail": "empty RUNPATH is not mistaken for a working-directory search"})

    redacted = lens(version, "demo", lua_path=empty_path, cpath=cpath, cwd=tmp,
                    extra_args=["--redact"])
    assert redacted.returncode == 0, redacted.stderr.decode("utf-8", "replace")
    redacted_report = parse_json_report(redacted)
    assert redacted_report["redacted"] is True
    assert "/home/lens-private-unique/private-libs" not in redacted.stdout.decode(), \
        redacted.stdout.decode()
    assert str(dependency_library) not in redacted.stdout.decode(), redacted.stdout.decode()
    assert "DT_RUNPATH" in findings(redacted_report)["C_FILE"]["evidence"]
    subcases.append({"id": "R12.l", "status": "pass",
                     "detail": "redacts private path embedded in ELF metadata"})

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
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert "C_FILE" in findings(report)
    actual = oracle(version, "assert(require('demo') == true)", cwd=tmp,
                    env_extra={"LUA_PATH": empty_path, "LUA_CPATH": str(versioned.parent / "?.so")})
    assert actual.returncode == 0, actual.stderr.decode()
    subcases.append({"id": "R12.d", "status": "pass", "detail": "default-version symbol loads"})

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
    assert b"GNU timeout" in proc.stderr and b"coreutils" in proc.stderr
    subcases.append({"id": "R12.h", "status": "pass", "detail": "missing utility"})

    timeout_stat_only = tmp / "tools-stat-only"
    timeout_stat_only.mkdir()
    os.symlink("/usr/bin/timeout", timeout_stat_only / "timeout")
    os.symlink("/usr/bin/stat", timeout_stat_only / "stat")
    os.symlink("/usr/bin/head", timeout_stat_only / "head")
    lua_file = tmp / "lua-without-readelf" / "demo.lua"
    lua_file.parent.mkdir()
    lua_file.write_text('return "source"\n')
    proc = lens(version, "demo", lua_path=str(lua_file.parent / "?.lua"),
                cpath=str(native.parent.parent / "?.so"), cwd=tmp,
                env_extra={"REQUIRE_LENS_TOOL_PATH": str(timeout_stat_only)})
    assert proc.returncode == 0, proc.stderr.decode()
    native_proc = lens(version, "demo.core", lua_path=empty_path,
                       cpath=str(native.parent.parent / "?.so"), cwd=tmp,
                       env_extra={"REQUIRE_LENS_TOOL_PATH": str(timeout_stat_only)})
    assert native_proc.returncode == 3, native_proc.stderr.decode()
    native_report = parse_json_report(native_proc)
    assert "INSPECTION_LIMIT" in findings(native_report)
    subcases.append({"id": "R12.i", "status": "pass",
                     "detail": "Lua lookup works without optional readelf"})

    no_head = tmp / "tools-without-head"
    no_head.mkdir()
    os.symlink("/usr/bin/timeout", no_head / "timeout")
    os.symlink("/usr/bin/stat", no_head / "stat")
    source_proc = lens(version, "demo", lua_path=str(lua_file.parent / "?.lua"),
                       cpath=str(native.parent.parent / "?.so"), cwd=tmp,
                       env_extra={"REQUIRE_LENS_TOOL_PATH": str(no_head)})
    assert source_proc.returncode == 3, source_proc.stderr.decode()
    source_report = parse_json_report(source_proc)
    assert source_report["outcome"] == "uncertain"
    assert source_report["selected"]["path"] == str(lua_file)
    assert "INSPECTION_LIMIT" in findings(source_report)
    subcases.append({"id": "R12.m", "status": "pass",
                     "detail": "missing head preserves selection and reports bytecode uncertainty"})

    if version == "5.4.8":
        pid_file = tmp / "readelf-hang.pid"
        started = time.monotonic()
        proc = lens(version, "demo.core", lua_path=empty_path,
                    cpath=str(native.parent.parent / "?.so"), cwd=tmp,
                    env_extra={"REQUIRE_LENS_TOOL_PATH": str(tools),
                               "RL_READELF_MODE": "hang",
                               "RL_HANG_PID_FILE": str(pid_file)})
        elapsed = time.monotonic() - started
        assert proc.returncode == 3, proc.stderr.decode()
        assert 10 <= elapsed < 25, elapsed
        pid = int(pid_file.read_text())
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            pass
        else:
            stat = Path(f"/proc/{pid}/stat")
            assert stat.is_file() and stat.read_text().rpartition(") ")[2].split()[0] == "Z"
        assert "INSPECTION_LIMIT" in findings(parse_json_report(proc))
        subcases.append({"id": "R12.j", "status": "pass",
                         "detail": "hung readelf timed out and was terminated"})
