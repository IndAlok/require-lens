import subprocess
from pathlib import Path
from rl_harness import base_env, lens, lua_bin, oracle, parse_json_report


def compiler(version: str) -> list[str]:
    return [str(lua_bin(version).with_name("luac")), "-o"]


def compile_module(version: str, source: Path, output: Path) -> None:
    if version == "luajit-2.1":
        env = base_env()
        env.update(RL_BYTECODE_SOURCE=str(source), RL_BYTECODE_OUTPUT=str(output))
        code = (
            'local chunk = assert(loadfile(os.getenv("RL_BYTECODE_SOURCE"))); '
            'local file = assert(io.open(os.getenv("RL_BYTECODE_OUTPUT"), "wb")); '
            'file:write(string.dump(chunk)); file:close()'
        )
        proc = subprocess.run([str(lua_bin(version)), "-e", code], cwd=str(source.parent),
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              check=False, timeout=15)
        assert proc.returncode == 0, proc.stderr.decode(errors="replace")
        assert output.is_file() and output.stat().st_size > 0
        return
    command = compiler(version)
    command.extend([str(output), str(source)])
    proc = subprocess.run(command, cwd=str(source.parent), env=base_env(),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          check=False, timeout=15)
    assert proc.returncode == 0, proc.stderr.decode(errors="replace")
    assert output.is_file() and output.stat().st_size > 0


def alternate(version: str) -> str:
    if version == "5.4.8":
        return "5.4.8-int32"
    if version == "5.4.8-int32":
        return "5.4.8"
    if version == "5.3.6":
        return "5.4.8"
    if version == "luajit-2.1":
        return "5.4.8"
    return "5.3.6"


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    source = tmp / "module.lua"
    marker = tmp / "bytecode.marker"
    source.write_text(
        'local f = assert(io.open(os.getenv("RL_BYTECODE_MARKER"), "w"))\n'
        'f:write("executed")\nf:close()\nreturn "bytecode"\n',
        encoding="utf-8")

    matching_tree = tmp / "matching"
    matching_tree.mkdir()
    matching = matching_tree / "compiled.lua"
    compile_module(version, source, matching)
    env = {
        "LUA_PATH": str(matching_tree / "?.lua"),
        "LUA_CPATH": str(tmp / "empty" / "?.so"),
        "RL_BYTECODE_MARKER": str(marker),
    }
    actual = oracle(version, 'assert(require("compiled") == "bytecode")',
                    cwd=tmp, env_extra=env)
    assert actual.returncode == 0, actual.stderr.decode(errors="replace")
    assert marker.read_text() == "executed"
    marker.unlink()

    proc = lens(version, "compiled", lua_path=env["LUA_PATH"], cpath=env["LUA_CPATH"],
                env_extra={"RL_BYTECODE_MARKER": str(marker)}, cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode(errors="replace")
    report = parse_json_report(proc)
    assert report["outcome"] == "located"
    assert report["selected"] == {"stage": "lua", "path": str(matching)}
    lua_finding = next(item for item in report["findings"] if item["code"] == "LUA_FILE")
    assert "bytecode header" in lua_finding["evidence"].lower(), lua_finding
    assert "remaining chunk was not validated" in lua_finding["evidence"]
    assert not marker.exists(), "static bytecode inspection executed the compiled module"
    subcases.append({"id": "R19.match", "status": "pass",
                     "detail": "matching bytecode loaded by oracle; static header matched"})

    puc = version != "luajit-2.1"
    minor = int(version.split(".")[1]) if puc else 1
    for label, prefix, should_load in (
        ("bom", b"\xef\xbb\xbf", puc and minor >= 2),
        ("shebang", b"#!/usr/bin/lua\n", puc),
        ("bom-shebang", b"\xef\xbb\xbf#!/usr/bin/lua\n", puc and minor >= 2),
    ):
        prelude_tree = tmp / ("prelude-" + label)
        prelude_tree.mkdir()
        candidate = prelude_tree / "prefixed.lua"
        candidate.write_bytes(prefix + matching.read_bytes())
        prelude_env = dict(env, LUA_PATH=str(prelude_tree / "?.lua"))
        actual = oracle(version, 'assert(require("prefixed") == "bytecode")',
                        cwd=tmp, env_extra=prelude_env)
        assert (actual.returncode == 0) == should_load, (
            version, label, actual.stderr.decode(errors="replace"))
        if should_load:
            assert marker.read_text() == "executed"
            marker.unlink()
        proc = lens(version, "prefixed", lua_path=prelude_env["LUA_PATH"],
                    cpath=env["LUA_CPATH"],
                    env_extra={"RL_BYTECODE_MARKER": str(marker)}, cwd=tmp)
        rejected_outcome = "blocked" if puc or label != "bom" else "uncertain"
        expected_exit = 0 if should_load else (1 if rejected_outcome == "blocked" else 3)
        assert proc.returncode == expected_exit, (
            version, label, proc.returncode, proc.stdout.decode(errors="replace"),
            proc.stderr.decode(errors="replace"))
        report = parse_json_report(proc)
        finding = next((item for item in report["findings"]
                        if item["code"] == "LUA_FILE"), None)
        detected = finding is not None and "bytecode header" in finding["evidence"].lower()
        assert detected == should_load, (version, label, finding)
        if not should_load:
            assert report["outcome"] == rejected_outcome, (version, label, report)
            if rejected_outcome == "blocked":
                assert finding is not None, (version, label, report)
                assert "compiler rejects" in finding["evidence"].lower(), finding
            else:
                limit = next(item for item in report["findings"]
                             if item["code"] == "INSPECTION_LIMIT")
                assert "unknown" in limit["evidence"].lower(), limit
        assert not marker.exists(), "static prelude inspection executed the module"
    subcases.append({"id": "R19.preludes", "status": "pass",
                     "detail": "prefix outcomes match each loader; rejected input is blocked or uncertain without execution"})

    different_version = alternate(version)
    mismatch_tree = tmp / "mismatch"
    mismatch_tree.mkdir()
    mismatched = mismatch_tree / "wrong.lua"
    compile_module(different_version, source, mismatched)
    mismatch_env = dict(env, LUA_PATH=str(mismatch_tree / "?.lua"))
    actual = oracle(version, 'require("wrong")', cwd=tmp, env_extra=mismatch_env)
    assert actual.returncode != 0, "oracle accepted incompatible bytecode"
    proc = lens(version, "wrong", lua_path=mismatch_env["LUA_PATH"],
                cpath=env["LUA_CPATH"], cwd=tmp)
    assert proc.returncode == 1, proc.stderr.decode(errors="replace")
    report = parse_json_report(proc)
    assert report["outcome"] == "blocked"
    assert report["selected"] == {"stage": "lua", "path": str(mismatched)}
    finding = next(item for item in report["findings"] if item["code"] == "LUA_FILE")
    assert "will reject" in finding["evidence"].lower(), finding
    subcases.append({"id": "R19.mismatch", "status": "pass",
                     "detail": f"{version} rejected {different_version} bytecode in oracle and static check"})
