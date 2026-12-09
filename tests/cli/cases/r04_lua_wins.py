from pathlib import Path
from rl_harness import build_c_module, candidate_paths, lens, oracle, parse_json_report, states_by_path, write


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    tree = tmp / "tree"
    tree.mkdir()
    write(tree / "x.lua", 'return "lua wins"\n')
    # A native candidate with the same module name must be shadowed by Lua.
    src = tmp / "tiny.c"
    src.write_text('int luaopen_x(void *L) { (void)L; return 0; }\n')
    build_c_module(version, src, tree / "x.so")

    env = {"LUA_PATH": str(tree / "?.lua"), "LUA_CPATH": str(tree / "?.so")}
    proc = oracle(version, 'print((require("x")))', cwd=tmp, env_extra=env)
    assert proc.returncode == 0
    assert proc.stdout.decode().strip() == "lua wins"

    proc = lens(version, "x", lua_path=env["LUA_PATH"], cpath=env["LUA_CPATH"], cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "lua", "path": str(tree / "x.lua")}
    assert states_by_path(report)[str(tree / "x.so")] == "shadowed"
    subcases.append({"id": "R04.a", "status": "pass", "detail": "Lua wins over native"})

    bad = tmp / "bad"
    write(bad / "bad.lua", "this is not valid lua !!!\n")
    proc = oracle(version, 'local ok, err = pcall(require, "bad"); print(ok); print(err)',
                  cwd=tmp, env_extra={"LUA_PATH": str(bad / "?.lua"),
                                      "LUA_CPATH": str(tmp / "empty/?.so")})
    assert proc.returncode == 0
    assert proc.stdout.decode().splitlines()[0] == "false"

    proc = lens(version, "bad", lua_path=str(bad / "?.lua"),
                cpath=str(tmp / "empty/?.so"), cwd=tmp)
    assert proc.returncode == 1, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "lua", "path": str(bad / "bad.lua")}
    assert report["outcome"] == "blocked"
    lua_finding = next(f for f in report["findings"] if f["code"] == "LUA_FILE")
    assert "compiler rejects" in lua_finding["evidence"]
    assert "line 1" in lua_finding["evidence"]
    subcases.append({"id": "R04.b", "status": "pass",
                     "detail": "selected syntax-error source is blocked without execution"})
