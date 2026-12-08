from pathlib import Path
from rl_harness import lens, oracle, parse_json_report, states_by_path, write


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    first = tmp / "first"
    second = tmp / "second"
    write(first / "a" / "b.lua", 'return "first"\n')
    write(second / "a" / "b.lua", 'return "second"\n')
    template = str(first / "?.lua") + ";" + str(second / "?.lua")

    proc = oracle(version, 'print((require("a.b")))', cwd=tmp,
                  env_extra={"LUA_PATH": template, "LUA_CPATH": str(tmp / "empty/?.so")})
    assert proc.returncode == 0
    assert proc.stdout.decode().strip() == "first"

    proc = lens(version, "a.b", lua_path=template,
                cpath=str(tmp / "empty/?.so"), cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    states = states_by_path(report)
    assert report["selected"] == {"stage": "lua", "path": str(first / "a/b.lua")}
    assert states[str(first / "a/b.lua")] == "selected"
    assert states[str(second / "a/b.lua")] == "shadowed"
    assert "SHADOWED" in [f["code"] for f in report["findings"]]
    subcases.append({"id": "R02.a", "status": "pass", "detail": "first tree wins"})

    swapped = str(second / "?.lua") + ";" + str(first / "?.lua")
    proc = oracle(version, 'print((require("a.b")))', cwd=tmp,
                  env_extra={"LUA_PATH": swapped, "LUA_CPATH": str(tmp / "empty/?.so")})
    assert proc.stdout.decode().strip() == "second"
    proc = lens(version, "a.b", lua_path=swapped,
                cpath=str(tmp / "empty/?.so"), cwd=tmp)
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "lua", "path": str(second / "a/b.lua")}
    assert states_by_path(report)[str(first / "a/b.lua")] == "shadowed"
    subcases.append({"id": "R02.b", "status": "pass", "detail": "swap changes winner"})
