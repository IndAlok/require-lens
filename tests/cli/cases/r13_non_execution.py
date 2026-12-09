import os
import shutil
import time
from pathlib import Path
from rl_harness import build_c_module, findings, lens, oracle, parse_json_report, write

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

    if version == "5.4.8":
        race_tools = tmp / "race-tools"
        race_tools.mkdir()
        os.symlink("/usr/bin/timeout", race_tools / "timeout")
        head_tool = race_tools / "head"
        head_tool.write_text("""#!/usr/bin/python3
import os, sys
with open(os.environ['RL_RACE_HEAD_PID'], 'w') as handle:
    handle.write(str(os.getpid()))
os.execv('/usr/bin/head', ['head', *sys.argv[1:]])
""")
        head_tool.chmod(0o755)
        stat_tool = race_tools / "stat"
        stat_tool.write_text("""#!/usr/bin/python3
import os, subprocess, sys
if '--version' in sys.argv:
    print('stat (GNU coreutils) 9.4')
    raise SystemExit(0)
result = subprocess.run(['/usr/bin/stat', *sys.argv[1:]],
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
if sys.argv[-1] == os.environ.get('RL_RACE_TARGET'):
    os.unlink(sys.argv[-1])
    os.mkfifo(sys.argv[-1])
sys.stdout.buffer.write(result.stdout)
sys.stderr.buffer.write(result.stderr)
raise SystemExit(result.returncode)
""")
        stat_tool.chmod(0o755)
        race_tree = tmp / "race-tree"
        candidate = race_tree / "demo.so"
        build_c_module(version, FIXTURES / "demo_core.c", candidate)
        head_pid_file = tmp / "race-head.pid"
        started = time.monotonic()
        proc = lens(version, "demo", lua_path=empty_path,
                    cpath=str(race_tree / "?.so"), cwd=tmp, timeout=12,
                    env_extra={"REQUIRE_LENS_TOOL_PATH": str(race_tools),
                               "RL_RACE_TARGET": str(candidate),
                               "RL_RACE_HEAD_PID": str(head_pid_file)})
        elapsed = time.monotonic() - started
        assert proc.returncode == 3, proc.stderr.decode()
        assert elapsed < 8, f"replaced FIFO was not bounded: {elapsed:.2f}s"
        assert "INSPECTION_LIMIT" in findings(parse_json_report(proc))
        assert candidate.is_fifo(), "race fixture did not replace the candidate"
        head_pid = int(head_pid_file.read_text())
        try:
            os.kill(head_pid, 0)
        except ProcessLookupError:
            pass
        else:
            state = Path(f"/proc/{head_pid}/stat")
            assert state.is_file() and state.read_text().rpartition(") ")[2].split()[0] == "Z", \
                "timed-out header reader is still running"
        subcases.append({"id": "R13.d", "status": "pass",
                         "detail": f"path replacement bounded in {elapsed:.3f}s"})
