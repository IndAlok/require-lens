from pathlib import Path
import json
from rl_harness import effective_searchpath_error, is_lua51_style, lens, oracle, parse_json_report, write


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    generic = tmp / "generic"
    versioned = tmp / "versioned"
    write(generic / "envmod.lua", 'return "generic"\n')
    write(versioned / "envmod.lua", 'return "versioned"\n')
    suffix = "5_1" if version == "luajit-2.1" else version[:3].replace(".", "_")
    env = {
        "LUA_PATH": str(generic / "?.lua"),
        "LUA_CPATH": str(tmp / "generic/?.so"),
        f"LUA_PATH_{suffix}": str(versioned / "?.lua"),
        f"LUA_CPATH_{suffix}": str(tmp / "versioned/?.so"),
    }
    proc = lens(version, "envmod", env_extra=env, cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    expected_root = generic if is_lua51_style(version) else versioned
    assert report["selected"]["path"] == str(expected_root / "envmod.lua")
    subcases.append({"id": "R06.a", "status": "pass",
                     "detail": "runtime-specific environment path precedence"})

    # Compare the candidate list with the interpreter's own expansion of a
    # doubled-separator path in a tree where no candidate can exist.
    marker = tmp / "__rl_no_such_dir_3b71"
    path = str(marker / "a/?.lua") + ";;" + str(marker / "b/?.lua")
    proc = lens(version, "no_such_mod_3b71", env_extra={"LUA_PATH": path,
                                                       "LUA_CPATH": str(marker / "?.so")},
                cwd=tmp)
    assert proc.returncode in (1, 3), proc.stderr.decode()
    report = parse_json_report(proc)
    actual = [c["path"] for c in report["candidates"] if c["stage"] == "lua"]
    expected = effective_searchpath_error(
        version, "no_such_mod_3b71",
        env_extra={"LUA_PATH": path, "LUA_CPATH": str(marker / "?.so")}, cwd=tmp)
    assert actual == expected, (actual, expected)
    subcases.append({"id": "R06.b", "status": "pass", "detail": "doubled separators"})

    marker = tmp / "init.marker"
    hook = tmp / "hook.lua"
    hook.write_text(f"local h=io.open({str(marker)!r},'w'); h:write('ran'); h:close()\n")
    init_value = "dofile(" + json.dumps(str(hook)) + ")"
    env = {
        "LUA_PATH": str(tmp / "generic/?.lua"),
        "LUA_CPATH": str(tmp / "generic/?.so"),
        "LUA_INIT": init_value,
        f"LUA_INIT_{suffix}": init_value,
    }
    proc = lens(version, "envmod", env_extra=env, cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert not marker.exists(), "init hook ran"
    assert set(report["runtime"]["init_suppressed"]) == {"LUA_INIT", f"LUA_INIT_{suffix}"}
    assert any("generic" in c["path"] for c in report["candidates"])
    subcases.append({"id": "R06.c", "status": "pass", "detail": "init suppressed, paths retained"})
