import shutil
from pathlib import Path
from elf_fixtures import build_all, readelf_machine
from rl_harness import findings, lens, parse_json_report


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    fixtures = build_all(tmp / "fixtures")
    expectations = {
        "synthetic-elf32-be.so": ("observed", "blocked", 1),
        "synthetic-x86-64-be.so": ("observed", "blocked", 1),
        "synthetic-aarch64-le.so": ("observed", "blocked", 1),
        "synthetic-not-elf.so": ("observed", "blocked", 1),
        "synthetic-truncated.so": ("likely", "uncertain", 3),
        "synthetic-bad-class.so": ("likely", "uncertain", 3),
        "synthetic-bad-encoding.so": ("likely", "uncertain", 3),
        "synthetic-bad-ident-version.so": ("likely", "uncertain", 3),
        "synthetic-et-exec.so": ("observed", "blocked", 1),
        "synthetic-et-rel.so": ("observed", "blocked", 1),
        "synthetic-aarch64-full.so": ("observed", "blocked", 1),
    }
    empty_path = str(tmp / "empty/?.lua")
    for name, (confidence, outcome, exit_code) in expectations.items():
        case_dir = tmp / name.replace(".so", "")
        case_dir.mkdir()
        target = case_dir / "fixture.so"
        shutil.copyfile(fixtures[name], target)
        proc = lens(version, "fixture", lua_path=empty_path,
                    cpath=str(case_dir / "?.so"), cwd=tmp)
        assert proc.returncode == exit_code, (name, proc.returncode,
                                              proc.stderr.decode())
        report = parse_json_report(proc)
        assert report["outcome"] == outcome, (name, report["outcome"])
        mismatch = findings(report)["ELF_MISMATCH"]
        assert mismatch["confidence"] == confidence, (name, mismatch)
        subcases.append({"id": "R09." + name, "status": "pass",
                         "detail": f"{confidence}/{outcome}"})

    header_text = readelf_machine(fixtures["synthetic-aarch64-full.so"])
    assert "AArch64" in header_text
    subcases.append({"id": "R09.readelf", "status": "pass",
                     "detail": "independent readelf -h machine check"})
