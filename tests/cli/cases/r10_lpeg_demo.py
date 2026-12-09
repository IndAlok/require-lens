from pathlib import Path
import subprocess
from rl_harness import REPO, SkipCase, findings, lens, lua_bin, oracle, parse_json_report


def build_lpeg(include_version: str, output: Path) -> None:
    include = REPO / ".deps" / f"lua-{include_version}" / "include"
    sources = sorted((REPO / ".cache" / "src" / "lpeg-1.1.0").glob("*.c"))
    output.parent.mkdir(parents=True, exist_ok=True)
    proc = subprocess.run(
        ["gcc", "-shared", "-fPIC", "-O2", "-I", str(include),
         *[str(s) for s in sources], "-o", str(output)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert proc.returncode == 0, proc.stderr.decode("utf-8", "replace")


def symbol_tokens(path: Path) -> set[str]:
    output = subprocess.check_output(["readelf", "--wide", "--dyn-syms", str(path)])
    return set(output.decode().split())


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    if version in ("5.5.1", "luajit-2.1"):
        raise SkipCase("the LPeg ABI case covers PUC Lua 5.3.6 and 5.4.8")
    modules = tmp / "modules"
    build_lpeg("5.3.6", modules / "5.3.6" / "lpeg.so")
    build_lpeg("5.4.8", modules / "5.4.8" / "lpeg.so")
    (tmp / "empty").mkdir()

    tokens_53 = symbol_tokens(modules / "5.3.6/lpeg.so")
    tokens_54 = symbol_tokens(modules / "5.4.8/lpeg.so")
    assert "luaopen_lpeg" in tokens_53 and "luaopen_lpeg" in tokens_54
    assert "lua_newuserdata" in tokens_53
    assert "lua_newuserdatauv" in tokens_54
    subcases.append({"id": "R10.symbols", "status": "pass",
                     "detail": "readelf verified both builds"})

    combinations = [
        ("5.3.6", "5.3.6", 0, "located", False),
        ("5.4.8", "5.3.6", 3, "uncertain", True),
        ("5.4.8", "5.4.8", 0, "located", False),
    ]
    for runtime, build, expected_exit, expected_outcome, expect_hint in combinations:
        env = {"LUA_PATH": "./empty/?.lua", "LUA_CPATH": f"./modules/{build}/?.so"}
        code = 'local p=require("lpeg"); print(p.match(p.P("lua"),"lua"))'
        proc = oracle(runtime, code, cwd=tmp, env_extra=env)
        if expect_hint:
            assert proc.returncode != 0
            assert b"undefined symbol: lua_newuserdata" in proc.stderr
        else:
            assert proc.returncode == 0, proc.stderr.decode()
            assert proc.stdout.decode().strip() == "4"
        proc = lens(version, "lpeg", lua_path="./empty/?.lua",
                    cpath=f"./modules/{build}/?.so", cwd=tmp,
                    lua_path_override=str(lua_bin(runtime)))
        assert proc.returncode == expected_exit, proc.stderr.decode()
        report = parse_json_report(proc)
        assert report["outcome"] == expected_outcome
        assert report["selected"] == {"stage": "c", "path": f"./modules/{build}/lpeg.so"}
        assert ("ABI_IMPORT_HINT" in findings(report)) == expect_hint
        assert "luaopen_lpeg" in findings(report)["C_FILE"]["evidence"]
        subcases.append({"id": f"R10.{runtime}.{build}", "status": "pass",
                         "detail": expected_outcome})
