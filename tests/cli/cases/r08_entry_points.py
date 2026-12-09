from pathlib import Path
from rl_harness import build_c_module, findings, lens, oracle, parse_json_report, states_by_path

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty_path = str(tmp / "empty/?.lua")

    first = tmp / "first"
    second = tmp / "second"
    build_c_module(version, FIXTURES / "other_entry.c", first / "demo.so")
    build_c_module(version, FIXTURES / "hyphen_primary.c", second / "demo.so")
    cpath = str(first / "?.so") + ";" + str(second / "?.so")
    proc = oracle(version, 'local ok,err=pcall(require,"demo"); print(ok); print(err)',
                  cwd=tmp, env_extra={"LUA_PATH": empty_path, "LUA_CPATH": cpath})
    assert proc.returncode == 0
    assert proc.stdout.decode().splitlines()[0] == "false"
    assert str(first / "demo.so") in proc.stdout.decode()
    proc = lens(version, "demo", lua_path=empty_path, cpath=cpath, cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "c", "path": str(first / "demo.so")}
    entry = findings(report)["ENTRY_UNCONFIRMED"]
    assert "luaopen_demo" in entry["evidence"]
    assert "direct C searcher" in entry["evidence"]
    assert states_by_path(report)[str(second / "demo.so")] == "shadowed"
    subcases.append({"id": "R08.a", "status": "pass", "detail": "direct missing entry"})

    root = tmp / "root"
    build_c_module(version, FIXTURES / "other_entry.c", root / "demo.so")
    proc = oracle(version, 'local ok,err=pcall(require,"demo.core"); print(ok); print(err)',
                  cwd=tmp, env_extra={"LUA_PATH": empty_path,
                                      "LUA_CPATH": str(root / "?.so")})
    assert proc.returncode == 0
    assert proc.stdout.decode().splitlines()[0] == "false"
    proc = lens(version, "demo.core", lua_path=empty_path,
                cpath=str(root / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] is None
    assert report["outcome"] == "uncertain"
    assert states_by_path(report)[str(root / "demo.so")] == "entrypoint_unconfirmed"
    entry = findings(report)["ENTRY_UNCONFIRMED"]
    assert "luaopen_demo_core" in entry["evidence"]
    assert "all-in-one C searcher" in entry["evidence"]
    subcases.append({"id": "R08.b", "status": "pass", "detail": "root missing submodule entry"})

    root_second = tmp / "root-second"
    build_c_module(version, FIXTURES / "other_entry.c", root / "demo.so")
    build_c_module(version, FIXTURES / "demo_core.c", root_second / "demo.so")
    two_roots = str(root / "?.so") + ";" + str(root_second / "?.so")
    proc = oracle(version, 'local m=require("demo.core"); print(m.answer)', cwd=tmp,
                  env_extra={"LUA_PATH": empty_path, "LUA_CPATH": two_roots})
    assert proc.returncode != 0
    assert str(root / "demo.so") in proc.stderr.decode()
    assert str(root_second / "demo.so") not in proc.stderr.decode()
    proc = lens(version, "demo.core", lua_path=empty_path, cpath=two_roots, cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    states = states_by_path(report)
    assert report["selected"] is None
    assert report["outcome"] == "uncertain"
    assert states[str(root / "demo.so")] == "entrypoint_unconfirmed"
    assert states[str(root_second / "demo.so")] == "shadowed"
    subcases.append({"id": "R08.e", "status": "pass",
                     "detail": "first readable root library stops root-template lookup"})

    undef = tmp / "undef"
    build_c_module(version, FIXTURES / "undefined_entry.c", undef / "demo.so")
    proc = lens(version, "demo", lua_path=empty_path,
                cpath=str(undef / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    entry = findings(report)["ENTRY_UNCONFIRMED"]
    assert "undefined symbol" in entry["evidence"]
    subcases.append({"id": "R08.c", "status": "pass", "detail": "undefined-only match"})

    hidden = tmp / "hidden"
    build_c_module(version, FIXTURES / "hidden_entry.c", hidden / "demo.so")
    import subprocess
    symbols = subprocess.check_output(
        ["readelf", "--wide", "--syms", str(hidden / "demo.so")]).decode()
    assert "luaopen_demo" in symbols, "fixture lost its hidden/local match"
    proc = lens(version, "demo", lua_path=empty_path,
                cpath=str(hidden / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    entry = findings(report)["ENTRY_UNCONFIRMED"]
    assert "does not export" in entry["evidence"]
    subcases.append({"id": "R08.d", "status": "pass", "detail": "hidden match"})
