import json
import os
import subprocess
from pathlib import Path
from rl_harness import REPO, build_c_module, findings, launcher, lens, lua_bin, parse_json_report, write

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty_path = str(tmp / "empty/?.lua")
    empty_cpath = str(tmp / "empty/?.so")

    shadow = tmp / "shadow"
    marker = tmp / "shadow.marker"
    for name in ("util", "platform", "resolver", "elf", "rules", "render", "main"):
        write(shadow / f"{name}.lua", f"""
local h = io.open(os.getenv('RL_SHADOW_MARKER'), 'w')
h:write('executed')
h:close()
return {{}}
""")
    fixture = tmp / "fixture"
    write(fixture / "sample.lua", 'return "sample"\n')
    env_extra = {"RL_SHADOW_MARKER": str(marker)}
    proc = lens(version, "sample",
                lua_path=str(shadow / "?.lua") + ";" + str(fixture / "?.lua"),
                cpath=empty_cpath, cwd=tmp, env_extra=env_extra)
    assert proc.returncode == 0, proc.stderr.decode()
    assert not marker.exists(), "a tool-module shadow file executed"
    with_shadow = parse_json_report(proc)
    proc = lens(version, "sample", lua_path=str(fixture / "?.lua"),
                cpath=empty_cpath, cwd=tmp)
    without_shadow = parse_json_report(proc)
    assert with_shadow["selected"] == without_shadow["selected"]
    assert [f["code"] for f in with_shadow["findings"]] == \
           [f["code"] for f in without_shadow["findings"]]
    subcases.append({"id": "R17.a", "status": "pass", "detail": "tool module shadows inert"})

    hostile = tmp / "hostile ' \" $ ` - dir"
    write(hostile / "q.lua", 'return "quoted"\n')
    proc = lens(version, "q", lua_path=str(hostile / "?.lua"),
                cpath=empty_cpath, cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "lua", "path": str(hostile / "q.lua")}

    native = hostile / "demo" / "core.so"
    build_c_module(version, FIXTURES / "demo_core.c", native)
    proc = lens(version, "demo.core", lua_path=empty_path,
                cpath=str(hostile / "?.so"), cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "c", "path": str(native)}
    assert "C_FILE" in findings(report)
    subcases.append({"id": "R17.b", "status": "pass", "detail": "hostile argument quoting"})

    link = tmp / "lua link"
    os.symlink(lua_bin(version), link)
    proc = lens(version, "math", lua_path=empty_path, cpath=empty_cpath,
                cwd=tmp, lua_path_override=str(link))
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["runtime"]["executable"] == str(link)
    assert not any("not the program running" in limit for limit in report["limits"])
    subcases.append({"id": "R17.c", "status": "pass", "detail": "symlinked interpreter"})

    prefix = tmp / "prefix with space"
    proc = subprocess.run(["make", "install", f"PREFIX={prefix}"], cwd=str(REPO),
                          env={"LC_ALL": "C", "PATH": "/usr/bin:/bin", "HOME": str(tmp)},
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert proc.returncode == 0, proc.stderr.decode()
    fixture_cpath = str(tmp / "native" / "?.so")
    env = {"LC_ALL": "C", "PATH": "/usr/bin:/bin", "LUA_PATH": str(fixture / "?.lua"),
           "LUA_CPATH": fixture_cpath}
    source_run = subprocess.run(
        [str(launcher()), "--lua", str(lua_bin(version)), "--format", "json", "sample"],
        cwd=str(tmp), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    installed_run = subprocess.run(
        [str(prefix / "bin/require-lens"), "--lua", str(lua_bin(version)),
         "--format", "json", "sample"],
        cwd=str(tmp), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert source_run.returncode == installed_run.returncode
    assert source_run.stdout == installed_run.stdout
    subcases.append({"id": "R17.d", "status": "pass", "detail": "source/installed parity"})
