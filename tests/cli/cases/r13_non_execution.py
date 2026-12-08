import os
import time
from pathlib import Path
from rl_harness import build_c_module, lens, oracle, parse_json_report, write

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty_path = str(tmp / "empty/?.lua")

    lua_marker = tmp / "lua.marker"
    lua_tree = tmp / "luatree"
    write(lua_tree / "marker.lua", f"""
local path = os.getenv('RL_LUA_MARKER')
if path then
  local h = io.open(path, 'w')
  h:write('ran')
  h:close()
end
return {{}}
""")
    env = {"LUA_PATH": str(lua_tree / "?.lua"),
           "LUA_CPATH": str(tmp / "empty/?.so"),
           "RL_LUA_MARKER": str(lua_marker)}
    proc = oracle(version, 'require("marker")', cwd=tmp, env_extra=env)
    assert proc.returncode == 0, proc.stderr.decode()
    assert lua_marker.exists(), "Lua marker fixture is not effective"
    lua_marker.unlink()
    proc = lens(version, "marker", lua_path=env["LUA_PATH"],
                cpath=env["LUA_CPATH"], cwd=tmp,
                env_extra={"RL_LUA_MARKER": str(lua_marker)})
    assert proc.returncode == 0, proc.stderr.decode()
    assert not lua_marker.exists(), "Require Lens executed Lua candidate"
    subcases.append({"id": "R13.a", "status": "pass", "detail": "Lua side effects absent"})

    native_marker = tmp / "native.marker"
    native_tree = tmp / "nativetree"
    build_c_module(version, FIXTURES / "marker_ctor.c", native_tree / "marker.so")
    env = {"LUA_PATH": empty_path, "LUA_CPATH": str(native_tree / "?.so"),
           "RL_NATIVE_MARKER": str(native_marker)}
    proc = oracle(version, 'require("marker")', cwd=tmp, env_extra=env)
    assert proc.returncode == 0, proc.stderr.decode()
    assert native_marker.exists(), "native constructor fixture is not effective"
    native_marker.unlink()
    proc = lens(version, "marker", lua_path=empty_path,
                cpath=env["LUA_CPATH"], cwd=tmp,
                env_extra={"RL_NATIVE_MARKER": str(native_marker)})
    assert proc.returncode == 0, proc.stderr.decode()
    assert not native_marker.exists(), "Require Lens ran the ELF constructor"
    subcases.append({"id": "R13.b", "status": "pass", "detail": "ELF constructor absent"})

    fifo = tmp / "fifo"
    fifo.mkdir()
    os.mkfifo(fifo / "fifo_mod.lua")
    started = time.monotonic()
    proc = lens(version, "fifo_mod", lua_path=str(fifo / "?.lua"),
                cpath=str(tmp / "empty/?.so"), cwd=tmp, timeout=10)
    elapsed = time.monotonic() - started
    assert proc.returncode == 3
    assert elapsed < 10, "FIFO candidate blocked"
    subcases.append({"id": "R13.c", "status": "pass", "detail": f"FIFO in {elapsed:.3f}s"})
