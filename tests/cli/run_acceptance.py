#!/usr/bin/env python3
"""Run Require Lens acceptance cases R01-R18 and write machine-readable results."""
from __future__ import annotations

import argparse
import importlib
import json
import sys
import tempfile
import time
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from rl_harness import LUA_VERSIONS, REPO, Result, SkipCase  # noqa: E402

ALL_CASES = [f"r{i:02d}" for i in range(1, 19)]
FAST_CASES = ["r01", "r02", "r03", "r04", "r05", "r06", "r14"]
CASE_MODULES = {
    path.stem.split("_")[0]: path.stem
    for path in (Path(__file__).resolve().parent / "cases").glob("r[0-9][0-9]_*.py")
}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", choices=LUA_VERSIONS)
    parser.add_argument("--suite", choices=["fast", "all"], default="all")
    parser.add_argument("--out", default=str(REPO / "build" / "test-results"))
    parser.add_argument("--cases", nargs="*")
    args = parser.parse_args()

    versions = [args.version] if args.version else list(LUA_VERSIONS)
    cases = args.cases or (FAST_CASES if args.suite == "fast" else ALL_CASES)
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    failures = 0
    for version in versions:
        results = []
        for case_name in cases:
            module = importlib.import_module(f"cases.{CASE_MODULES[case_name]}")
            result = Result(case=case_name.upper(), version=version, status="pass")
            started = time.monotonic()
            with tempfile.TemporaryDirectory(prefix=f"require-lens-{case_name}-") as tmp:
                try:
                    module.run(version, Path(tmp), result.subcases)
                except SkipCase as skip:
                    result.status = "skip"
                    result.reason = str(skip)
                except Exception as exc:  # noqa: BLE001 - test harness reports failures
                    result.status = "fail"
                    result.reason = traceback.format_exc()
                    failures += 1
            result.duration = time.monotonic() - started
            results.append(result.to_json())
            print(f"{result.case} {version}: {result.status.upper()}"
                  + (f" ({result.reason})" if result.reason else ""))
            for sub in result.subcases:
                print(f"  {sub.get('id', '?')}: {sub.get('status', '?')}"
                      + (f" - {sub.get('detail', '')}" if sub.get("detail") else ""))
        payload = {"version": version, "results": results}
        (out_dir / f"acceptance-{version}.json").write_text(
            json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
