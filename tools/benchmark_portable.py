"""Time fresh source lookups with the extracted portable launcher."""
from datetime import datetime, timezone
import hashlib
import json
import os
import platform
import runpy
import statistics
import sys
import time


def measure_portable(lua, extracted, work, output):
    work.mkdir()
    module = work / "bench_target.lua"
    module.write_bytes(b"return true\n")
    launcher = extracted / "bin" / "require-lens.py"
    capture = runpy.run_path(str(launcher))["run_bounded_process"]
    env = {key: value for key, value in os.environ.items()
           if not key.upper().startswith(("LUA_", "LUAJIT_", "REQUIRE_LENS_"))
           and key.upper() not in ("PYTHONPATH", "PYTHONHOME", "LD_PRELOAD")}
    env.update(LUA_PATH=str(work / "?.lua"), LUA_CPATH=str(work / "?.not-installed"),
               LC_ALL="C", LANG="C")
    lookup = ("if not package.searchpath then os.exit(78) end; "
              "io.write(assert(package.searchpath('bench_target',package.path)))")
    commands = {"portable_cli": [sys.executable, "-I", "-S", str(launcher), "--lua",
                                 str(lua), "--format", "json", "bench_target"],
                "package_searchpath": [str(lua), "-e", lookup]}

    def run(name):
        start = time.perf_counter_ns()
        raw, errors, status = capture(commands[name], work, env, 15, 65536, 4096)
        elapsed = (time.perf_counter_ns() - start) / 1_000_000
        if name == "package_searchpath" and status == 78:
            return None
        if status != 0:
            raise ValueError(f"{name} exited {status}: {errors[:500]!r}")
        if name == "portable_cli":
            result = json.loads(raw)
            if result.get("outcome") != "located":
                raise ValueError("portable benchmark did not locate the source")
            found = result["selected"]["path"]
        else:
            found = os.fsdecode(raw)
        if not os.path.samefile(found, module):
            raise ValueError(f"{name} selected the wrong fixture")
        return round(elapsed, 3)

    active = [name for name in commands if run(name) is not None]
    samples = {name: [] for name in active}
    for index in range(7):
        for name in (active if index % 2 == 0 else reversed(active)):
            samples[name].append(run(name))
    version, err, status = capture([str(lua), "-v"], work, env, 5, 4096, 4096)
    if status:
        raise ValueError("could not identify the benchmark runtime")
    report = {
        "schema_version": 1, "measured_at_utc": datetime.now(timezone.utc).isoformat(),
        "host": {"system": platform.system(), "machine": platform.machine(),
                 "python": platform.python_version()},
        "runtime": (version + err).decode("utf-8", "replace").strip(),
        "launcher_sha256": hashlib.sha256(launcher.read_bytes()).hexdigest(),
        "bundle_sha256": hashlib.sha256(
            (extracted / "share/require-lens/require-lens.lua").read_bytes()).hexdigest(),
        "method": "One warm-up, then seven timed fresh processes in alternating order. "
                  "Wall time includes bounded output capture. No RSS measurement.",
        "cases": {name: {"samples_ms": values, "median_ms": statistics.median(values)}
                  for name, values in samples.items()},
    }
    if "package_searchpath" not in samples:
        report["cases"]["package_searchpath"] = {"status": "unavailable"}
    output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
