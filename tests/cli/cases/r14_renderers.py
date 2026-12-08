import json
import os
import re
from pathlib import Path
from rl_harness import REPO, build_c_module, finding_codes, findings, launcher, lens, lua_bin, parse_json_report, write

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def codes_from_text(data: bytes) -> list[str]:
    return sorted(m.decode() for m in re.findall(rb"\n  \d+\. ([A-Z_]+)", data))


def check_pair(version: str, tmp: Path, subcases: list[dict], case_id: str,
               module: str, *, lua_path: str, cpath: str,
               env_extra: dict[str, str] | None = None,
               expected_exit: int | None = None,
               expected_selected: str | None = None) -> dict:
    json_proc = lens(version, module, lua_path=lua_path, cpath=cpath,
                     cwd=tmp, fmt="json", env_extra=env_extra)
    text_proc = lens(version, module, lua_path=lua_path, cpath=cpath,
                     cwd=tmp, fmt="text", env_extra=env_extra)
    assert json_proc.returncode == text_proc.returncode, case_id
    if expected_exit is not None:
        assert json_proc.returncode == expected_exit, (case_id, json_proc.stderr)
    report = parse_json_report(json_proc)
    assert text_proc.stdout, case_id
    assert sorted(finding_codes(report)) == codes_from_text(text_proc.stdout), case_id
    assert json_proc.stderr == b"", case_id
    if report["selected"] is None:
        assert b"resolves to" not in text_proc.stdout.splitlines()[0], case_id
    elif report["selected"]["stage"] == "loaded":
        assert b"already loaded" in text_proc.stdout, case_id
    elif report["selected"]["stage"] == "preload":
        assert b"preloaded" in text_proc.stdout, case_id
    else:
        if expected_selected is not None:
            assert expected_selected.encode() in text_proc.stdout, case_id
    return report


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty = tmp / "empty"
    empty.mkdir()
    empty_path = str(empty / "?.lua")
    empty_cpath = str(empty / "?.so")

    report = check_pair(version, tmp, subcases, "R14.loaded", "math",
                        lua_path=empty_path, cpath=empty_cpath, expected_exit=0)
    assert report["limits"] == []
    subcases.append({"id": "R14.a", "status": "pass", "detail": "text/JSON parity, empty limits"})

    write(tmp / "lua" / "mod.lua", 'return "mod"\n')
    check_pair(version, tmp, subcases, "R14.lua", "mod",
               lua_path=str(tmp / "lua/?.lua"), cpath=empty_cpath, expected_exit=0,
               expected_selected=str(tmp / "lua/mod.lua"))
    subcases.append({"id": "R14.b", "status": "pass", "detail": "Lua file parity"})

    check_pair(version, tmp, subcases, "R14.missing", "absent_mod",
               lua_path=str(empty / "?.lua"), cpath=empty_cpath, expected_exit=1)
    subcases.append({"id": "R14.c", "status": "pass", "detail": "NO_MATCH parity"})

    directory = tmp / "dir" / "dirmod.lua"
    directory.mkdir(parents=True)
    check_pair(version, tmp, subcases, "R14.dir", "dirmod",
               lua_path=str(tmp / "dir/?.lua"), cpath=empty_cpath, expected_exit=1,
               expected_selected=str(directory))
    subcases.append({"id": "R14.d", "status": "pass", "detail": "DIRECTORY_MATCH parity"})

    native = tmp / "native" / "demo" / "core.so"
    build_c_module(version, FIXTURES / "demo_core.c", native)
    check_pair(version, tmp, subcases, "R14.native", "demo.core",
               lua_path=empty_path, cpath=str(tmp / "native/?.so"),
               expected_exit=0, expected_selected=str(native))
    subcases.append({"id": "R14.e", "status": "pass", "detail": "native parity"})

    # Two identical JSON runs must be byte-identical.
    first = lens(version, "demo.core", lua_path=empty_path,
                 cpath=str(tmp / "native/?.so"), cwd=tmp, fmt="json")
    second = lens(version, "demo.core", lua_path=empty_path,
                  cpath=str(tmp / "native/?.so"), cwd=tmp, fmt="json")
    assert first.stdout == second.stdout
    json.loads(first.stdout.decode())
    subcases.append({"id": "R14.f", "status": "pass", "detail": "byte-identical goldens"})

    # Tabs, quotes and control bytes in a path must round-trip in JSON and be
    # escaped in terminal output.
    weird_name = "weird\tname \" ' \\ \n"
    weird_dir = tmp / weird_name
    write(weird_dir / "weird.lua", 'return "weird"\n')
    weird_template = str(weird_dir / "?.lua")
    proc = lens(version, "weird", lua_path=weird_template,
                cpath=empty_cpath, cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    selected = report["selected"]["path"]
    assert selected == str(weird_dir / "weird.lua")
    assert b"weird\tname" not in proc.stdout
    text = lens(version, "weird", lua_path=weird_template,
                cpath=empty_cpath, cwd=tmp, fmt="text")
    assert b"weird\tname" not in text.stdout
    assert b"\\x09" in text.stdout and b"\\x0a" in text.stdout
    subcases.append({"id": "R14.g", "status": "pass", "detail": "control-byte escaping"})

    # Invalid UTF-8 path bytes become U+FFFD plus a reversible hex field.
    raw_dir = os.fsencode(tmp) + b"/bad-\xff-dir"
    os.mkdir(raw_dir)
    raw_file = raw_dir + b"/weird.lua"
    with open(raw_file, "wb") as handle:
        handle.write(b'return "bad"\n')
    raw_template = os.fsdecode(raw_dir) + "/?.lua"
    proc = lens(version, "weird", lua_path=raw_template,
                cpath=empty_cpath, cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    candidate = next(c for c in report["candidates"] if c["state"] == "selected")
    assert "\ufffd" in candidate["path"]
    assert bytes.fromhex(candidate["path_hex"]) == raw_file
    text = lens(version, "weird", lua_path=raw_template,
                cpath=empty_cpath, cwd=tmp, fmt="text")
    assert b"\xff" not in text.stdout
    assert b"\\xff" in text.stdout
    subcases.append({"id": "R14.h", "status": "pass", "detail": "invalid UTF-8 path"})

    # CLI errors, help and version streams/statuses.
    errors = [
        ([launcher(), "--help"], 0),
        ([launcher(), "--version"], 0),
        ([launcher()], 2),
        ([launcher(), "--lua", "relative/lua", "math"], 2),
        ([launcher(), "--lua", str(lua_bin(version)), "--format", "xml", "math"], 2),
        ([launcher(), "--lua", str(lua_bin(version)), "a", "b"], 2),
        ([launcher(), "--lua", str(lua_bin(version)), "--bogus", "a"], 2),
        ([launcher(), "--lua", str(lua_bin(version)), "a..b"], 2),
        ([launcher(), "--lua", str(lua_bin(version)), "a/b"], 2),
        ([launcher(), "--lua", str(lua_bin(version)), ".a"], 2),
        ([launcher(), "--lua", str(lua_bin(version)), "a."], 2),
        ([launcher(), "--lua", str(lua_bin(version)), "a" * 256], 2),
    ]
    for command, expected in errors:
        proc = __import__("subprocess").run(
            [str(part) for part in command], cwd=str(tmp),
            env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
            stdout=__import__("subprocess").PIPE, stderr=__import__("subprocess").PIPE,
            check=False)
        assert proc.returncode == expected, (command, proc.returncode, proc.stderr)
        if expected == 0:
            assert proc.stdout
            assert proc.stderr == b""
        else:
            assert proc.stdout == b""
            assert proc.stderr
    subcases.append({"id": "R14.i", "status": "pass", "detail": "CLI streams and exits"})

    # Unsupported runtimes: Lua 5.1/5.2, 32-bit integers, a LuaJIT-like global,
    # a non-Linux package.config and an interpreter without io.popen.
    import subprocess
    for legacy in ("5.1.5", "5.2.4"):
        proc = subprocess.run(
            [str(launcher()), "--lua", str(REPO / ".deps" / f"lua-{legacy}" / "bin/lua"),
             "--format", "json", "math"],
            cwd=str(tmp), env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
        assert proc.returncode == 2, (legacy, proc.returncode)
        assert proc.stdout == b""
        assert b"supports stock Lua 5.3, 5.4 and 5.5" in proc.stderr
    proc = subprocess.run(
        [str(launcher()), "--lua", str(REPO / ".deps" / "lua-5.4.8-int32" / "bin/lua"),
         "math"],
        cwd=str(tmp), env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert proc.returncode == 2
    assert b"64-bit-integer" in proc.stderr

    def wrapper(name: str, code: str) -> Path:
        path = tmp / name
        path.write_text("#!/bin/sh\nexec \"" + str(lua_bin(version)) + "\" -e '"
                        + code + "' \"$@\"\n")
        path.chmod(0o755)
        return path

    jit_wrapper = wrapper("jit-wrapper", "jit = {}")
    proc = subprocess.run(
        [str(launcher()), "--lua", str(jit_wrapper), "math"], cwd=str(tmp),
        env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert proc.returncode == 2
    assert b"LuaJIT" in proc.stderr

    config_wrapper = wrapper("config-wrapper", 'package.config = "\\n;\\n?\\n!\\n-"')
    proc = subprocess.run(
        [str(launcher()), "--lua", str(config_wrapper), "math"], cwd=str(tmp),
        env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert proc.returncode == 2
    assert b"unsupported package.config" in proc.stderr

    popen_wrapper = wrapper("popen-wrapper", "io.popen = nil")
    proc = subprocess.run(
        [str(launcher()), "--lua", str(popen_wrapper), "math"], cwd=str(tmp),
        env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert proc.returncode == 2
    assert b"POSIX support" in proc.stderr
    subcases.append({"id": "R14.j", "status": "pass",
                     "detail": "runtime support boundary"})
