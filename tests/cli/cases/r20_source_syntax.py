import os
from pathlib import Path
from rl_harness import lens, oracle, parse_json_report


def observed_require(version: str, module: str, tree: Path, cwd: Path) -> bool:
    result = oracle(version,
                    f'local ok = pcall(require, "{module}"); print(ok and "ok" or "fail")',
                    cwd=cwd,
                    env_extra={"LUA_PATH": str(tree / "?.lua"),
                               "LUA_CPATH": str(cwd / "empty/?.so")})
    assert result.returncode == 0, result.stderr.decode("utf-8", "replace")
    return result.stdout.strip() == b"ok"


def diagnose(version: str, module: str, tree: Path, cwd: Path):
    return lens(version, module, lua_path=str(tree / "?.lua"),
                cpath=str(cwd / "empty/?.so"), cwd=cwd)


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    valid_tree = tmp / "valid"
    valid_tree.mkdir()
    marker = tmp / "source-executed"
    (valid_tree / "valid.lua").write_text(
        'local f = assert(io.open(os.getenv("RL_SOURCE_MARKER"), "w"))\n'
        'f:write("ran")\nf:close()\nreturn "source-ok"\n')
    env = {"LUA_PATH": str(valid_tree / "?.lua"),
           "LUA_CPATH": str(tmp / "empty/?.so"),
           "RL_SOURCE_MARKER": str(marker)}
    actual = oracle(version, 'assert(require("valid") == "source-ok")',
                    cwd=tmp, env_extra=env)
    assert actual.returncode == 0, actual.stderr.decode("utf-8", "replace")
    marker.unlink()
    proc = diagnose(version, "valid", valid_tree, tmp)
    assert proc.returncode == 0, proc.stderr.decode("utf-8", "replace")
    report = parse_json_report(proc)
    assert report["outcome"] == "located"
    assert "compiler accepted" in next(
        item["evidence"] for item in report["findings"] if item["code"] == "LUA_FILE")
    assert not marker.exists(), "compile-only source inspection executed the chunk"
    subcases.append({"id": "R20.valid", "status": "pass",
                     "detail": "target compiler accepts source without executing it"})

    bad_tree = tmp / "syntax-error"
    bad_tree.mkdir()
    bad_source = bad_tree / "broken.lua"
    bad_source.write_text('local = "private_source_token"\n')
    assert not observed_require(version, "broken", bad_tree, tmp)
    proc = diagnose(version, "broken", bad_tree, tmp)
    assert proc.returncode == 1, proc.stderr.decode("utf-8", "replace")
    report = parse_json_report(proc)
    assert report["outcome"] == "blocked"
    assert report["selected"]["path"] == str(bad_source)
    evidence = next(item["evidence"] for item in report["findings"]
                    if item["code"] == "LUA_FILE")
    assert "compiler rejects" in evidence and "line 1" in evidence
    assert "private_source_token" not in proc.stdout.decode("utf-8", "replace")
    subcases.append({"id": "R20.syntax", "status": "pass",
                     "detail": "syntax failure matches require and omits source text"})

    cases = {
        "plain": b"return true\n",
        "bom": b"\xef\xbb\xbfreturn true\n",
        "shebang": b"#!/usr/bin/env lua\nreturn true\n",
        "bom_shebang": b"\xef\xbb\xbf#!/usr/bin/env lua\nreturn true\n",
        "hash_not_shebang": b"#not-a-shebang\nreturn true\n",
        "line_directive": b'# 42 "generated.lua"\nreturn true\n',
        "malformed_directive": b'# 42 "generated.lua" extra\nreturn true\n',
        "cr_shebang": b"#!/usr/bin/env lua\rlocal = 1\r",
    }
    for label, payload in cases.items():
        tree = tmp / ("prefix-" + label)
        tree.mkdir()
        (tree / "prefixed.lua").write_bytes(payload)
        accepted = observed_require(version, "prefixed", tree, tmp)
        proc = diagnose(version, "prefixed", tree, tmp)
        assert proc.returncode == (0 if accepted else 1), (
            label, accepted, proc.returncode, proc.stderr.decode("utf-8", "replace"))
        report = parse_json_report(proc)
        assert report["outcome"] == ("located" if accepted else "blocked")
    subcases.append({"id": "R20.prefix", "status": "pass",
                     "detail": "BOM and shebang source behavior matches the target loader"})

    large_tree = tmp / "large"
    large_tree.mkdir()
    large_source = large_tree / "large.lua"
    large_source.write_bytes(b" " * (1024 * 1024 + 1))
    proc = diagnose(version, "large", large_tree, tmp)
    assert proc.returncode == 3, proc.stderr.decode("utf-8", "replace")
    report = parse_json_report(proc)
    assert report["outcome"] == "uncertain"
    assert report["selected"]["path"] == str(large_source)
    assert any(item["code"] == "INSPECTION_LIMIT" for item in report["findings"])
    subcases.append({"id": "R20.budget", "status": "pass",
                     "detail": "source-size limit preserves selection and reports uncertainty"})

    if version == "5.4.8":
        race_tree = tmp / "source-race"
        race_tree.mkdir()
        candidate = race_tree / "changing.lua"
        replacement = race_tree / "replacement.tmp"
        candidate.write_bytes(b"local = 1\n")
        replacement.write_bytes(b"return  1\n")
        assert candidate.stat().st_size == replacement.stat().st_size
        tool_dir = tmp / "source-race-tools"
        tool_dir.mkdir()
        os.symlink("/usr/bin/head", tool_dir / "head")
        os.symlink("/usr/bin/stat", tool_dir / "stat")
        timeout = tool_dir / "timeout"
        timeout.write_text(
            "#!/bin/sh\n"
            'case "$*" in *REQUIRE_LENS_SOURCE_SIZE=*)\n'
            '  /bin/mv -- "$RL_RACE_REPLACEMENT" "$RL_RACE_TARGET" || exit 1;;\n'
            "esac\n"
            'exec /usr/bin/timeout "$@"\n'
        )
        timeout.chmod(0o755)
        proc = lens(
            version, "changing", lua_path=str(race_tree / "?.lua"),
            cpath=str(tmp / "empty/?.so"), cwd=tmp,
            env_extra={"REQUIRE_LENS_TOOL_PATH": str(tool_dir),
                       "RL_RACE_REPLACEMENT": str(replacement),
                       "RL_RACE_TARGET": str(candidate)})
        assert proc.returncode == 3, (
            proc.returncode, proc.stdout.decode("utf-8", "replace"),
            proc.stderr.decode("utf-8", "replace"))
        report = parse_json_report(proc)
        assert report["outcome"] == "uncertain"
        assert report["selected"]["path"] == str(candidate)
        assert any(item["code"] == "INSPECTION_LIMIT" for item in report["findings"])
        assert candidate.read_bytes() == b"return  1\n"
        subcases.append({"id": "R20.same-size-change", "status": "pass",
                         "detail": "same-size replacement during compilation is uncertain"})

        before_tree = tmp / "source-race-before-compile"
        before_tree.mkdir()
        before_candidate = before_tree / "changing.lua"
        before_replacement = before_tree / "replacement.tmp"
        before_candidate.write_bytes(b"local = 1\n")
        before_replacement.write_bytes(b"return  1\n")
        before_tools = tmp / "source-race-before-tools"
        before_tools.mkdir()
        os.symlink("/usr/bin/timeout", before_tools / "timeout")
        os.symlink("/usr/bin/stat", before_tools / "stat")
        before_head = before_tools / "head"
        before_head.write_text(
            "#!/bin/sh\n"
            'if [ "$1" = "-c" ] && [ "$2" = "64" ] '
            '&& [ -n "${RL_RACE_REPLACEMENT-}" ]; then\n'
            '  /bin/mv -- "$RL_RACE_REPLACEMENT" "$RL_RACE_TARGET" || exit 1\n'
            "fi\n"
            'exec /usr/bin/head "$@"\n'
        )
        before_head.chmod(0o755)
        before_proc = lens(
            version, "changing", lua_path=str(before_tree / "?.lua"),
            cpath=str(tmp / "empty/?.so"), cwd=tmp,
            env_extra={"REQUIRE_LENS_TOOL_PATH": str(before_tools),
                       "RL_RACE_REPLACEMENT": str(before_replacement),
                       "RL_RACE_TARGET": str(before_candidate)})
        assert before_proc.returncode == 3, (
            before_proc.returncode, before_proc.stdout.decode("utf-8", "replace"),
            before_proc.stderr.decode("utf-8", "replace"))
        before_report = parse_json_report(before_proc)
        assert before_report["outcome"] == "uncertain"
        assert before_report["selected"]["path"] == str(before_candidate)
        assert before_candidate.read_bytes() == b"return  1\n", (
            before_candidate.read_bytes(), before_report)
        subcases.append({"id": "R20.same-size-before-compile", "status": "pass",
                         "detail": "same-size replacement after selection is uncertain"})
