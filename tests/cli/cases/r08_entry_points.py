import subprocess
import sys
from pathlib import Path
from rl_harness import (REPO, base_env, build_c_module, findings, lens, lua_bin, oracle,
                        parse_json_report, states_by_path)

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty_path = str(tmp / "empty/?.lua")

    first = tmp / "first"
    second = tmp / "second"
    build_c_module(version, FIXTURES / "other_entry.c", first / "demo.so")
    build_c_module(version, FIXTURES / "hyphen_primary.c", second / "demo.so")
    cpath = str(first / "?.so") + ";" + str(second / "?.so")
    proc = oracle(version, 'local ok,err=pcall(require,"demo"); print(ok); print(err)',
                  cwd=tmp, env_extra={"LUA_PATH": empty_path, "LUA_CPATH": cpath})
    assert proc.returncode == 0
    assert proc.stdout.decode().splitlines()[0] == "false"
    assert str(first / "demo.so") in proc.stdout.decode()
    proc = lens(version, "demo", lua_path=empty_path, cpath=cpath, cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "c", "path": str(first / "demo.so")}
    entry = findings(report)["ENTRY_UNCONFIRMED"]
    assert "luaopen_demo" in entry["evidence"]
    assert "direct C searcher" in entry["evidence"]
    assert states_by_path(report)[str(second / "demo.so")] == "shadowed"
    subcases.append({"id": "R08.a", "status": "pass", "detail": "direct missing entry"})

    root = tmp / "root"
    build_c_module(version, FIXTURES / "other_entry.c", root / "demo.so")
    proc = oracle(version, 'local ok,err=pcall(require,"demo.core"); print(ok); print(err)',
                  cwd=tmp, env_extra={"LUA_PATH": empty_path,
                                      "LUA_CPATH": str(root / "?.so")})
    assert proc.returncode == 0
    assert proc.stdout.decode().splitlines()[0] == "false"
    proc = lens(version, "demo.core", lua_path=empty_path,
                cpath=str(root / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] is None
    assert report["outcome"] == "uncertain"
    assert states_by_path(report)[str(root / "demo.so")] == "entrypoint_unconfirmed"
    entry = findings(report)["ENTRY_UNCONFIRMED"]
    assert "luaopen_demo_core" in entry["evidence"]
    assert "all-in-one C searcher" in entry["evidence"]
    subcases.append({"id": "R08.b", "status": "pass", "detail": "root missing submodule entry"})

    root_second = tmp / "root-second"
    build_c_module(version, FIXTURES / "other_entry.c", root / "demo.so")
    build_c_module(version, FIXTURES / "demo_core.c", root_second / "demo.so")
    two_roots = str(root / "?.so") + ";" + str(root_second / "?.so")
    proc = oracle(version, 'local m=require("demo.core"); print(m.answer)', cwd=tmp,
                  env_extra={"LUA_PATH": empty_path, "LUA_CPATH": two_roots})
    assert proc.returncode != 0
    assert str(root / "demo.so") in proc.stderr.decode()
    assert str(root_second / "demo.so") not in proc.stderr.decode()
    proc = lens(version, "demo.core", lua_path=empty_path, cpath=two_roots, cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    states = states_by_path(report)
    assert report["selected"] is None
    assert report["outcome"] == "uncertain"
    assert states[str(root / "demo.so")] == "entrypoint_unconfirmed"
    assert states[str(root_second / "demo.so")] == "shadowed"
    subcases.append({"id": "R08.e", "status": "pass",
                     "detail": "first readable root library stops root-template lookup"})

    undef = tmp / "undef"
    build_c_module(version, FIXTURES / "undefined_entry.c", undef / "demo.so")
    proc = lens(version, "demo", lua_path=empty_path,
                cpath=str(undef / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    entry = findings(report)["ENTRY_UNCONFIRMED"]
    assert "undefined symbol" in entry["evidence"]
    subcases.append({"id": "R08.c", "status": "pass", "detail": "undefined-only match"})

    hidden = tmp / "hidden"
    build_c_module(version, FIXTURES / "hidden_entry.c", hidden / "demo.so")
    import subprocess
    symbols = subprocess.check_output(
        ["readelf", "--wide", "--syms", str(hidden / "demo.so")]).decode()
    assert "luaopen_demo" in symbols, "fixture lost its hidden/local match"
    proc = lens(version, "demo", lua_path=empty_path,
                cpath=str(hidden / "?.so"), cwd=tmp)
    assert proc.returncode == 3, proc.stderr.decode()
    report = parse_json_report(proc)
    entry = findings(report)["ENTRY_UNCONFIRMED"]
    assert "does not export" in entry["evidence"]
    subcases.append({"id": "R08.d", "status": "pass", "detail": "hidden match"})

    if version == "luajit-2.1":
        interpreter = lua_bin(version)
        compiler_env = base_env()
        compiler_env["LUA_PATH"] = str(interpreter.parent.parent / "share/luajit-2.1/?.lua")
        source = tmp / "embedded.lua"
        source.write_text('return "embedded result"\n')
        obj = tmp / "embedded.o"
        lib = tmp / "embedded.so"
        subprocess.run([interpreter, "-b", "-n", "embedded.part", source, obj],
                       env=compiler_env, check=True, timeout=15)
        subprocess.run(["cc", "-shared", obj, "-o", lib],
                       env=compiler_env, check=True, timeout=15)
        cpath = str(tmp / "?.so")
        actual = oracle(version, 'print(require("embedded.part"))', cwd=tmp,
                        env_extra={"LUA_PATH": empty_path, "LUA_CPATH": cpath})
        assert actual.returncode == 0 and actual.stdout.strip() == b"embedded result"
        proc = lens(version, "embedded.part", lua_path=empty_path, cpath=cpath, cwd=tmp)
        report = parse_json_report(proc)
        assert proc.returncode == 3 and report["outcome"] == "uncertain"
        assert "luaJIT_BC_embedded_part" in findings(report)["C_FILE"]["evidence"]
        assert states_by_path(report)[str(lib)] == "entrypoint_unconfirmed"
        global_module = oracle(
            version, 'assert(package.loadlib(os.getenv("FIXTURE_SO"), "*")); '
            'assert(package.preload["embedded.part"] == nil); print(require("embedded.part"))',
            cwd=tmp, env_extra={"LUA_PATH": empty_path, "LUA_CPATH": empty_path,
                                "FIXTURE_SO": str(lib)})
        assert global_module.returncode == 0 and global_module.stdout.strip() == b"embedded result"
        assert any("process-global" in note for note in report["limits"])
        for portable in (False, True):
            for version_id, options in (
                (1, []), (2, ["--source-dependencies"]), (3, ["--dependency-graph"]),
                (4, ["--dependency-graph-depth", "2"]),
            ):
                if portable:
                    private = subprocess.run(
                        [sys.executable, REPO / "bin/require-lens.py", "--lua", interpreter,
                         "--format", "json", "--redact", *options, "embedded.part"],
                        cwd=tmp, env={**base_env(), "LUA_PATH": empty_path, "LUA_CPATH": cpath},
                        capture_output=True, timeout=15)
                else:
                    private = lens(version, "embedded.part", lua_path=empty_path, cpath=cpath,
                                   cwd=tmp, extra_args=["--redact", *options])
                result = parse_json_report(private)
                assert result["schema_version"] == version_id
                if version_id == 1:
                    assert result["module"] == "embedded.part"
                else:
                    assert result["module"].startswith("__rl_redacted_module_")
                    assert b"embedded.part" not in private.stdout
                    assert b"embedded_part" not in private.stdout
        subcases.append({"id": "R08.jit-redaction", "status": "pass",
                         "detail": "v1-v4 module redaction on both launchers"})
        subcases.append({"id": "R08.jit-bytecode", "status": "pass",
                         "detail": "LuaJIT loads a root library with only an embedded bytecode export"})
