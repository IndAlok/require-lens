import os
from pathlib import Path
from rl_harness import build_c_module, findings, lens, parse_json_report, states_by_path, write

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty_path = str(tmp / "empty/?.lua")
    empty_cpath = str(tmp / "empty/?.so")

    missing = ";".join(str(tmp / f"missing{i}" / "?.lua") for i in range(300))
    proc = lens(version, "x", lua_path=missing, cpath=empty_cpath, cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    lua_candidates = [c for c in report["candidates"] if c["stage"] == "lua"]
    assert len(lua_candidates) == 256
    assert any("more than 256" in limit for limit in report["limits"])
    assert report["outcome"] == "uncertain"
    subcases.append({"id": "R16.a", "status": "pass", "detail": "template budget before winner"})

    later_native = tmp / "later-native" / "x.so"
    build_c_module(version, FIXTURES / "neutral.c", later_native)
    proc = lens(version, "x", lua_path=missing,
                cpath=str(later_native.parent / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] is None
    assert states_by_path(report)[str(later_native)] == "provisional"
    subcases.append({"id": "R16.earlier-stage", "status": "pass",
                     "detail": "a cutoff prevents a later stage from selecting a definite winner"})

    winner = tmp / "winner"
    write(winner / "x.lua", 'return "winner"\n')
    templates = [str(winner / "?.lua")]
    templates += [str(tmp / f"later{i}" / "?.lua") for i in range(299)]
    proc = lens(version, "x", lua_path=";".join(templates),
                cpath=empty_cpath, cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "lua", "path": str(winner / "x.lua")}
    assert report["outcome"] == "located"
    assert any("more than 256" in limit for limit in report["limits"])
    subcases.append({"id": "R16.b", "status": "pass", "detail": "winner survives cutoff"})

    long_template = str(tmp / ("a" * 5000) / "?.lua")
    proc = lens(version, "x", lua_path=long_template, cpath=empty_cpath, cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["outcome"] == "uncertain"
    candidate = next(c for c in report["candidates"] if c["stage"] == "lua")
    assert candidate["state"] == "uninspected"
    assert any("4096 byte inspection budget" in limit for limit in report["limits"])
    subcases.append({"id": "R16.c", "status": "pass", "detail": "overlong path"})

    big = tmp / "big" / "big.so"
    big.parent.mkdir()
    with open(big, "wb") as handle:
        handle.truncate(64 * 1024 * 1024 + 1)
    proc = lens(version, "big", lua_path=empty_path,
                cpath=str(big.parent / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert "INSPECTION_LIMIT" in findings(report)
    assert any("64 MiB" in limit for limit in report["limits"])
    subcases.append({"id": "R16.d", "status": "pass", "detail": "64 MiB budget"})

    from cases.r12_readelf_edges import make_tools
    tools = tmp / "tools-huge-readelf"
    make_tools(tools, "huge")
    native = tmp / "native" / "demo" / "core.so"
    build_c_module(version, FIXTURES / "demo_core.c", native)
    proc = lens(version, "demo.core", lua_path=empty_path,
                cpath=str(native.parent.parent / "?.so"), cwd=tmp,
                env_extra={"REQUIRE_LENS_TOOL_PATH": str(tools),
                           "RL_READELF_MODE": "huge"})
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert any("2097152" in limit for limit in report["limits"])
    subcases.append({"id": "R16.e", "status": "pass", "detail": "readelf output budget"})

    stat_tools = tmp / "tools-stat"
    stat_tools.mkdir()
    os.symlink("/usr/bin/timeout", stat_tools / "timeout")
    os.symlink("/usr/bin/readelf", stat_tools / "readelf")
    stat_wrapper = stat_tools / "stat"
    stat_wrapper.write_text("""#!/usr/bin/python3
import os, sys
if '--version' in sys.argv:
    print('stat (GNU coreutils) 9.7')
    raise SystemExit(0)
if any('%f|' in arg and '%s|' in arg for arg in sys.argv):
    sys.stdout.write('A' * 5000)
    raise SystemExit(0)
os.execv('/usr/bin/stat', ['/usr/bin/stat'] + sys.argv[1:])
""")
    stat_wrapper.chmod(0o755)
    proc = lens(version, "x", lua_path=str(winner / "?.lua"),
                cpath=empty_cpath, cwd=tmp,
                env_extra={"REQUIRE_LENS_TOOL_PATH": str(stat_tools)})
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert states_by_path(report)[str(winner / "x.lua")] == "uninspected"
    assert any("4096" in limit for limit in report["limits"])
    subcases.append({"id": "R16.f", "status": "pass", "detail": "stat output budget"})

    many_c = ";".join(str(tmp / f"ctree{i}" / "?.so") for i in range(300))
    proc = lens(version, "x", lua_path=str(winner / "?.lua"),
                cpath=many_c, cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "lua", "path": str(winner / "x.lua")}
    assert report["outcome"] == "located"
    assert any("more than 256" in limit for limit in report["limits"])
    subcases.append({"id": "R16.g", "status": "pass", "detail": "later stage cutoff"})
