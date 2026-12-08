from pathlib import Path
from rl_harness import lens, oracle, parse_json_report, searchpath_error, states_by_path, write


def _check_case(version, tmp, subcases, case_id, module, template, setup,
                matching_file, run_cwd=None):
    run_cwd = run_cwd or tmp
    setup()
    hidden = matching_file.with_name(matching_file.name + ".rl-hidden")
    matching_file.rename(hidden)
    try:
        expected_trace = searchpath_error(version, module, template, cwd=run_cwd)
    finally:
        hidden.rename(matching_file)
    proc = lens(version, module, lua_path=template,
                cpath=str(tmp / "empty/?.so"), cwd=run_cwd)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    actual = [c["path"] for c in report["candidates"] if c["stage"] == "lua"]
    assert actual == expected_trace, (case_id, actual, expected_trace)
    return report


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    (tmp / "empty").mkdir()
    name = "a.b"

    def init_setup():
        write(tmp / "init" / "a" / "b" / "init.lua", 'return "init"\n')
    report = _check_case(version, tmp, subcases, "R03.a", name,
                         str(tmp / "init" / "?" / "init.lua"), init_setup,
                         tmp / "init/a/b/init.lua")
    assert report["selected"]["path"] == str(tmp / "init/a/b/init.lua")
    subcases.append({"id": "R03.a", "status": "pass", "detail": "?/init.lua"})

    def repeated_setup():
        write(tmp / "repeat" / "a" / "b.lua", 'return "repeat"\n')
    template = ";".join([str(tmp / "repeat" / "?.lua")] * 3)
    report = _check_case(version, tmp, subcases, "R03.b", name, template, repeated_setup,
                         tmp / "repeat/a/b.lua")
    paths = [c["path"] for c in report["candidates"] if c["stage"] == "lua"]
    assert paths == [str(tmp / "repeat/a/b.lua")] * 3
    subcases.append({"id": "R03.b", "status": "pass", "detail": "repeated templates"})

    def literal_setup():
        write(tmp / "literal" / "fixed.lua", 'return "fixed"\n')
    template = str(tmp / "literal" / "fixed.lua")
    report = _check_case(version, tmp, subcases, "R03.c", name, template, literal_setup,
                         tmp / "literal/fixed.lua")
    assert report["selected"]["path"] == str(tmp / "literal/fixed.lua")
    subcases.append({"id": "R03.c", "status": "pass", "detail": "literal template"})

    def two_marker_setup():
        write(tmp / "two" / "a" / "b" / "a" / "b.lua", 'return "two"\n')
    template = str(tmp / "two" / "?" / "?.lua")
    report = _check_case(version, tmp, subcases, "R03.d", name, template, two_marker_setup,
                         tmp / "two/a/b/a/b.lua")
    assert report["selected"]["path"] == str(tmp / "two/a/b/a/b.lua")
    subcases.append({"id": "R03.d", "status": "pass", "detail": "two markers"})

    write(tmp / "relative" / "r.lua", 'return "relative"\n')
    report = _check_case(version, tmp, subcases, "R03.e", "r",
                         "./?.lua", lambda: None, tmp / "relative/r.lua",
                         run_cwd=tmp / "relative")
    assert report["selected"]["path"] == "./r.lua"
    subcases.append({"id": "R03.e", "status": "pass", "detail": "relative path"})

    def percent_setup():
        write(tmp / "100%" / "p.lua", 'return "percent"\n')
    template = str(tmp / "100%" / "?.lua")
    report = _check_case(version, tmp, subcases, "R03.f", "p", template, percent_setup,
                         tmp / "100%/p.lua")
    assert report["selected"]["path"] == str(tmp / "100%/p.lua")
    subcases.append({"id": "R03.f", "status": "pass", "detail": "percent path"})
