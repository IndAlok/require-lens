from pathlib import Path
from rl_harness import build_c_module, findings, lens, oracle, parse_json_report

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty_path = str(tmp / "empty/?.lua")

    direct = tmp / "direct"
    build_c_module(version, FIXTURES / "demo_core.c", direct / "demo" / "core.so")
    env = {"LUA_PATH": empty_path, "LUA_CPATH": str(direct / "?.so")}
    proc = oracle(version, 'local m=require("demo.core"); print(m.answer())',
                  cwd=tmp, env_extra=env)
    assert proc.returncode == 0, proc.stderr.decode()
    assert proc.stdout.decode().strip() == "42"
    proc = lens(version, "demo.core", lua_path=empty_path,
                cpath=env["LUA_CPATH"], cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "c", "path": str(direct / "demo/core.so")}
    c_file = findings(report)["C_FILE"]
    assert "luaopen_demo_core" in c_file["evidence"]
    assert "direct C searcher" in c_file["evidence"]
    subcases.append({"id": "R07.a", "status": "pass", "detail": "direct demo/core"})

    allinone = tmp / "allinone"
    build_c_module(version, FIXTURES / "demo_core.c", allinone / "demo.so")
    env = {"LUA_PATH": empty_path, "LUA_CPATH": str(allinone / "?.so")}
    proc = oracle(version, 'local m=require("demo.core"); print(m.answer())',
                  cwd=tmp, env_extra=env)
    assert proc.returncode == 0, proc.stderr.decode()
    assert proc.stdout.decode().strip() == "42"
    proc = lens(version, "demo.core", lua_path=empty_path,
                cpath=env["LUA_CPATH"], cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "croot", "path": str(allinone / "demo.so")}
    c_file = findings(report)["C_FILE"]
    assert "luaopen_demo_core" in c_file["evidence"]
    assert "all-in-one C searcher" in c_file["evidence"]
    subcases.append({"id": "R07.b", "status": "pass", "detail": "all-in-one demo.so"})

    primary = tmp / "hyphen-primary"
    build_c_module(version, FIXTURES / "hyphen_primary.c", primary / "demo-core.so")
    env = {"LUA_PATH": empty_path, "LUA_CPATH": str(primary / "?.so")}
    proc = oracle(version, 'local m=require("demo-core"); print(m.which())',
                  cwd=tmp, env_extra=env)
    assert proc.returncode == 0, proc.stderr.decode()
    assert proc.stdout.decode().strip() == "primary"
    proc = lens(version, "demo-core", lua_path=empty_path,
                cpath=env["LUA_CPATH"], cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "c", "path": str(primary / "demo-core.so")}
    assert "luaopen_demo" in findings(report)["C_FILE"]["evidence"]
    subcases.append({"id": "R07.c", "status": "pass", "detail": "hyphen primary"})

    fallback = tmp / "hyphen-fallback"
    build_c_module(version, FIXTURES / "hyphen_fallback.c", fallback / "demo-core.so")
    env = {"LUA_PATH": empty_path, "LUA_CPATH": str(fallback / "?.so")}
    proc = oracle(version, 'local m=require("demo-core"); print(m.which())',
                  cwd=tmp, env_extra=env)
    assert proc.returncode == 0, proc.stderr.decode()
    assert proc.stdout.decode().strip() == "fallback"
    proc = lens(version, "demo-core", lua_path=empty_path,
                cpath=env["LUA_CPATH"], cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "c", "path": str(fallback / "demo-core.so")}
    c_file = findings(report)["C_FILE"]
    assert "luaopen_core" in c_file["evidence"]
    assert "compatibility spelling" in c_file["evidence"]
    subcases.append({"id": "R07.d", "status": "pass", "detail": "hyphen fallback"})
