from pathlib import Path
import os
import stat
from rl_harness import lens, oracle, parse_json_report, states_by_path, write


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty = tmp / "empty"
    empty.mkdir()
    template = str(empty / "?.lua")
    cpath = str(empty / "?.so")
    proc = oracle(version, 'local ok, err = pcall(require, "missing_mod"); print(ok)',
                  cwd=tmp, env_extra={"LUA_PATH": template, "LUA_CPATH": cpath})
    assert proc.returncode == 0
    assert proc.stdout.decode().strip() == "false"
    proc = lens(version, "missing_mod", lua_path=template, cpath=cpath, cwd=tmp)
    assert proc.returncode == 1, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["outcome"] == "blocked"
    assert report["selected"] is None
    assert "NO_MATCH" in [f["code"] for f in report["findings"]]
    subcases.append({"id": "R05.a", "status": "pass", "detail": "confined miss"})

    if os.geteuid() == 0:
        subcases.append({"id": "R05.b", "status": "skip",
                         "detail": "permission denial is ineffective as root"})
    else:
        denied = tmp / "denied"
        denied.mkdir()
        write(denied / "maybe.lua", 'return "denied"\n')
        denied.chmod(0)
        later = tmp / "later"
        write(later / "maybe.lua", 'return "later"\n')
        try:
            proc = lens(version, "maybe", lua_path=str(denied / "?.lua") + ";" + str(later / "?.lua"),
                        cpath=cpath, cwd=tmp)
            assert proc.returncode == 3, proc.stderr.decode()
            report = parse_json_report(proc)
            assert report["outcome"] == "uncertain"
            assert report["selected"] is None
            states = states_by_path(report)
            assert states[str(denied / "maybe.lua")] == "unreadable"
            assert states[str(later / "maybe.lua")] == "provisional"
            subcases.append({"id": "R05.b", "status": "pass", "detail": "denied directory"})
        finally:
            denied.chmod(0o700)

    # A directory in a Lua slot is selected by stock searchpath, then fails to load.
    directory_case = tmp / "directory"
    (directory_case / "dirmod.lua").mkdir(parents=True)
    proc = lens(version, "dirmod", lua_path=str(directory_case / "?.lua"),
                cpath=cpath, cwd=tmp)
    assert proc.returncode == 1
    report = parse_json_report(proc)
    assert "DIRECTORY_MATCH" in [f["code"] for f in report["findings"]]
    subcases.append({"id": "R05.c", "status": "pass", "detail": "directory match"})

    # Broken symlink is a normal miss, not an uncertainty.
    broken = tmp / "broken"
    broken.mkdir()
    (broken / "broken.lua").symlink_to(broken / "does-not-exist")
    proc = lens(version, "broken", lua_path=str(broken / "?.lua"),
                cpath=cpath, cwd=tmp)
    assert proc.returncode == 1
    report = parse_json_report(proc)
    assert states_by_path(report)[str(broken / "broken.lua")] == "missing"
    subcases.append({"id": "R05.d", "status": "pass", "detail": "broken symlink miss"})

    # FIFO candidate must not be opened, and must finish promptly.
    fifo = tmp / "fifo"
    fifo.mkdir()
    os.mkfifo(fifo / "fifo_mod.lua")
    proc = lens(version, "fifo_mod", lua_path=str(fifo / "?.lua"),
                cpath=cpath, cwd=tmp, timeout=10)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert states_by_path(report)[str(fifo / "fifo_mod.lua")] == "uninspected"
    subcases.append({"id": "R05.e", "status": "pass", "detail": "FIFO not opened"})
