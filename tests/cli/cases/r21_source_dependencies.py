from pathlib import Path
from rl_harness import lens, oracle, parse_json_report


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    tree = tmp / "source"
    tree.mkdir()
    marker = tmp / "source-executed"
    source = tree / "deps.lua"
    source.write_text(
        "-- require('commented')\n"
        "local text = \"require('quoted')\"\n"
        "local a = require('alpha.beta')\n"
        "local b = require[[gamma-delta]]\n"
        "local c = require(name)\n"
        "local d = require('prefix' .. suffix)\n"
        "table.require('field-call')\n"
        "local secret = 'source-only-secret'\n"
        "local f = assert(io.open(os.getenv('RL_SOURCE_MARKER'), 'w'))\n"
        "f:close()\n"
        "return true\n",
        encoding="utf-8",
    )
    proc = lens(
        version,
        "deps",
        lua_path=str(tree / "?.lua"),
        cpath=str(tmp / "empty/?.so"),
        cwd=tmp,
        env_extra={"RL_SOURCE_MARKER": str(marker)},
        extra_args=["--source-dependencies"],
    )
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    report = parse_json_report(proc)
    assert report["schema_version"] == 2
    analysis = report["source_analysis"]
    assert analysis["status"] == "partial"
    assert analysis["method"] == "bounded-lexical-scan"
    assert analysis["complete"] is False
    assert [(item["module"], item["line"]) for item in analysis["literal_requires"]] == [
        ("alpha.beta", 3), ("gamma-delta", 4)
    ]
    assert analysis["dynamic_calls"] == 2
    assert not marker.exists(), "dependency scanning executed the selected source"
    output = proc.stdout.decode("utf-8", "replace")
    assert all(value not in output for value in
               ("quoted", "commented", "source-only-secret"))
    text_proc = lens(
        version,
        "deps",
        lua_path=str(tree / "?.lua"),
        cpath=str(tmp / "empty/?.so"),
        cwd=tmp,
        env_extra={"RL_SOURCE_MARKER": str(marker)},
        fmt="text",
        extra_args=["--source-dependencies"],
    )
    assert text_proc.returncode == 0, text_proc.stderr.decode("utf-8", "replace")
    text = text_proc.stdout.decode("utf-8", "replace")
    assert "Paths were not resolved" in text
    assert "source-only-secret" not in text
    subcases.append({"id": "R21.lexical", "status": "pass",
                     "detail": "literal require evidence is bounded, incomplete, and non-executing"})

    line_source = tree / "line_endings.lua"
    line_source.write_bytes(
        b"local first = 1\rlocal a = require('cr.only')\r"
        b"-- require('hidden')\rrequire('after.comment')\r"
    )
    line_report = lens(
        version, "line_endings", lua_path=str(tree / "?.lua"),
        cpath=str(tmp / "empty/?.so"), cwd=tmp,
        extra_args=["--source-dependencies"],
    )
    assert line_report.returncode == 0, (line_report.stdout, line_report.stderr)
    line_analysis = parse_json_report(line_report)["source_analysis"]
    assert [(item["module"], item["line"]) for item in line_analysis["literal_requires"]] == [
        ("cr.only", 2), ("after.comment", 4)
    ]
    subcases.append({"id": "R21.lines", "status": "pass",
                     "detail": "CR-only line comments and literal locations match source lines"})

    # Compare decoded call arguments with an inert recorder, not the scanner.
    lines = [
        br'local value = "prefix" .. require("part\046one")',
        br'require("prefix\x2ename")',
        b'local continued = "skip\\' + b"\r\n" + b'this string"',
        b'require([=[\n\rlong.name]=])',
    ]
    if version != "5.1.5":
        lines.append(br'require("name\z' + b"\n\r" + b'  .suffix")')
    if version not in ("5.1.5", "5.2.4"):
        lines.append(br'require("utf\u{002e}name")')
    fixture = tree / "spellings.lua"
    fixture.write_bytes(b"\n\r".join(lines) + b"\n")
    observed = oracle(version,
                      'require = function(s) print(s); return "" end; '
                      'assert(loadfile(os.getenv("FIXTURE")))()',
                      cwd=tmp, env_extra={"FIXTURE": str(fixture)})
    assert observed.returncode == 0, observed.stderr
    scanned = lens(version, "spellings", lua_path=str(tree / "?.lua"),
                   cpath=str(tmp / "empty/?.so"), cwd=tmp,
                   extra_args=["--source-dependencies"])
    assert scanned.returncode == 0, scanned.stderr
    analysis = parse_json_report(scanned)["source_analysis"]
    calls = analysis["literal_requires"]
    assert [c["module"] for c in calls] == observed.stdout.decode("ascii").splitlines()
    expected_lines = [1, 2, 5] + ([7] if version != "5.1.5" else [])
    if version not in ("5.1.5", "5.2.4"):
        expected_lines.append(9)
    assert [c["line"] for c in calls] == expected_lines, (version, calls)
    assert not analysis["truncated"] and analysis["unsupported_literals"] == 0
    subcases.append({"id": "R21.spellings", "status": "pass",
                     "detail": "decoded names and physical lines agree with the interpreter fixture"})

    invalid_tree = tmp / "invalid"
    invalid_tree.mkdir()
    (invalid_tree / "broken.lua").write_text("local = 1\n")
    invalid = lens(
        version,
        "broken",
        lua_path=str(invalid_tree / "?.lua"),
        cpath=str(tmp / "empty/?.so"),
        cwd=tmp,
        extra_args=["--source-dependencies"],
    )
    assert invalid.returncode == 1, invalid.stderr.decode("utf-8", "replace")
    invalid_report = parse_json_report(invalid)
    assert invalid_report["schema_version"] == 2
    assert invalid_report["source_analysis"]["status"] == "unavailable"
    assert invalid_report["source_analysis"]["literal_requires"] == []
    subcases.append({"id": "R21.invalid", "status": "pass",
                     "detail": "syntax-rejected sources are not lexically reported"})
