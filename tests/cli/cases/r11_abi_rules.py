from pathlib import Path
import shutil
from rl_harness import build_c_module, findings, lens, parse_json_report

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"


def codes(report):
    return sorted({f["code"] for f in report["findings"]})


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty_path = str(tmp / "empty/?.lua")

    reverse = tmp / "reverse.so"
    build_c_module(version, FIXTURES / "reverse_uv.c", reverse, include_version="5.4.8")
    reverse_a = tmp / "label-a" / "5.3" / "reverse.so"
    reverse_b = tmp / "label-b" / "5.4" / "reverse.so"
    reverse_a.parent.mkdir(parents=True)
    reverse_b.parent.mkdir(parents=True)
    shutil.copyfile(reverse, reverse_a)
    shutil.copyfile(reverse, reverse_b)

    outcomes = []
    for tree in (reverse_a, reverse_b):
        proc = lens(version, "reverse", lua_path=empty_path,
                    cpath=str(tree.parent / "?.so"), cwd=tmp)
        report = parse_json_report(proc)
        outcomes.append((proc.returncode, report["outcome"], codes(report)))
        if version in ("5.1.5", "5.2.4", "5.3.6", "luajit-2.1"):
            assert proc.returncode == 3
            assert "ABI_IMPORT_HINT" in findings(report)
            assert "lua_newuserdatauv" in findings(report)["ABI_IMPORT_HINT"]["evidence"]
        else:
            assert proc.returncode == 0, proc.stderr.decode()
            assert "ABI_IMPORT_HINT" not in findings(report)
    assert outcomes[0] == outcomes[1], "directory label changed the ABI result"
    subcases.append({"id": "R11.reverse", "status": "pass",
                     "detail": "reverse hint and label invariance"})

    neutral = tmp / "neutral.so"
    build_c_module(version, FIXTURES / "neutral.c", neutral)
    neutral_a = tmp / "label-c" / "5.4" / "neutral.so"
    neutral_b = tmp / "label-d" / "5.3" / "neutral.so"
    neutral_a.parent.mkdir(parents=True)
    neutral_b.parent.mkdir(parents=True)
    shutil.copyfile(neutral, neutral_a)
    shutil.copyfile(neutral, neutral_b)
    for tree in (neutral_a, neutral_b):
        proc = lens(version, "neutral", lua_path=empty_path,
                    cpath=str(tree.parent / "?.so"), cwd=tmp)
        assert proc.returncode == 0, proc.stderr.decode()
        report = parse_json_report(proc)
        assert "ABI_IMPORT_HINT" not in findings(report)
        assert "C_FILE" in findings(report)
    subcases.append({"id": "R11.neutral", "status": "pass",
                     "detail": "no inferred version for neutral module"})
