#!/usr/bin/env python3
"""Reproducible Linux end-to-end benchmarks for Require Lens."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import io
import json
import math
import os
from pathlib import Path, PurePosixPath
import platform
import re
import selectors
import signal
import shutil
import statistics
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from typing import Optional


ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "bin" / "require-lens"
DIAGNOSTICS = ROOT / "src" / "diagnostics.lua"
VERSION = (ROOT / "VERSION").read_text(encoding="ascii").strip()
OUTPUT_LIMIT = 16 * 1024 * 1024
ARCHIVE_LIMIT = 64 * 1024 * 1024
ARCHIVE_MEMBER_LIMIT = 10000


class BenchmarkError(RuntimeError):
    pass


def clean_environment() -> dict[str, str]:
    """Keep runtime essentials, but drop Lua/Python startup hooks and preload injection."""
    names = ("PATH", "HOME", "TMPDIR", "LD_LIBRARY_PATH", "SYSTEMROOT")
    env = {name: os.environ[name] for name in names if name in os.environ}
    env.setdefault("PATH", "/usr/bin:/bin")
    env.update({"LC_ALL": "C", "LANG": "C", "TZ": "UTC",
                "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1",
                "PYTHONHASHSEED": "0"})
    return env


def process_tree_rss(pid: int, observed: set[int]) -> tuple[int, Optional[int]]:
    pending, seen = [pid], set()
    total, direct = 0, None
    while pending:
        current = pending.pop()
        if current in seen:
            continue
        seen.add(current)
        proc = Path("/proc", str(current))
        try:
            fields = dict(line.split(":", 1) for line in
                          (proc / "status").read_bytes().decode("ascii", "replace").splitlines()
                          if ":" in line)
            total += int(fields["VmRSS"].split()[0])
            if current == pid:
                direct = int(fields["VmHWM"].split()[0])
            else:
                observed.add(current)
            for task in (proc / "task").iterdir():
                try:
                    pending.extend(map(int, (task / "children").read_bytes().split()))
                except FileNotFoundError:
                    pass
        except (OSError, KeyError, ValueError):
            continue
    return total, direct


def signal_process_group(process_group: int, signal_number: int) -> None:
    try:
        os.killpg(process_group, signal_number)
    except ProcessLookupError:
        pass


@contextmanager
def exit_notification(pid: int):
    # A pidfd wakes immediately at exit. On older kernels, wait without reaping
    # so the process-group ID remains ours until cleanup.
    if hasattr(os, "pidfd_open"):
        try:
            fd = os.pidfd_open(pid)
        except OSError:
            pass
        else:
            try:
                yield fd
            finally:
                os.close(fd)
            return
    reader, writer = os.pipe()
    def notify():
        try:
            os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT)
        except ChildProcessError:
            pass
        finally:
            os.close(writer)
    waiter = threading.Thread(target=notify, daemon=True)
    waiter.start()
    try:
        yield reader
    finally:
        os.close(reader)


def run_command(command: list[str], *, env: dict[str, str], cwd: Path,
                timeout: float, collect_rss: bool = False,
                expected: tuple[int, ...] = (0,), observations=None
                ) -> tuple[int, Optional[int], bytes]:
    try:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   start_new_session=True)
    except OSError as exc:
        raise BenchmarkError(f"could not run {command[0]}: {exc}") from exc
    deadline = time.monotonic() + timeout
    output, errors = bytearray(), bytearray()
    peak, tree_peak, observed = None, None, set()
    try:
        with exit_notification(process.pid) as exited, selectors.DefaultSelector() as events:
            events.register(exited, selectors.EVENT_READ)
            events.register(process.stdout, selectors.EVENT_READ, output)
            events.register(process.stderr, selectors.EVENT_READ, errors)
            while events.get_map():
                remain = deadline - time.monotonic()
                if remain <= 0:
                    raise BenchmarkError(f"timed out after {timeout:g}s: {command[0]}")
                if collect_rss:
                    tree, direct = process_tree_rss(process.pid, observed)
                    if direct is not None:
                        peak = max(peak or 0, direct)
                    if tree:
                        tree_peak = max(tree_peak or 0, tree)
                for key, _ in events.select(min(remain, 0.002) if collect_rss else remain):
                    if key.fd == exited:
                        signal_process_group(process.pid, signal.SIGKILL)
                        events.unregister(key.fd)
                    else:
                        data = os.read(key.fd, min(65536, OUTPUT_LIMIT - len(key.data) + 1))
                        if not data:
                            events.unregister(key.fd)
                        elif len(data) + len(key.data) > OUTPUT_LIMIT:
                            raise BenchmarkError("benchmark command exceeded its output limit")
                        else:
                            key.data.extend(data)
    finally:
        signal_process_group(process.pid, signal.SIGKILL)
        process.wait()
        process.stdout.close()
        process.stderr.close()
    if process.returncode not in expected:
        raise BenchmarkError(f"command exited {process.returncode}: {command!r}\n"
                             f"stderr: {errors[-1000:].decode('utf-8', 'replace')}\n"
                             f"stdout tail: {output[-2000:].decode('utf-8', 'replace')}")
    if observations is not None and collect_rss:
        observations.update(sampled_tree_rss_kib=tree_peak,
                            observed_descendants=len(observed))
    return len(output), peak, bytes(output)


def lua_version(lua: Path, env: dict[str, str], cwd: Path) -> str:
    result = subprocess.run([str(lua), "-v"], cwd=cwd, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=10, check=False)
    if result.returncode != 0:
        raise BenchmarkError(f"cannot run trusted interpreter {lua}")
    return (result.stdout + result.stderr).decode("utf-8", "replace").strip().splitlines()[0]


def lua_path_list_separator(lua: Path, env: dict[str, str], cwd: Path) -> str:
    result = subprocess.run([str(lua), "-e", "io.write(package.config)"], cwd=cwd,
                            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=10, check=False)
    lines = result.stdout.decode("ascii", "strict").splitlines()
    if result.returncode != 0 or len(lines) < 2 or len(lines[1]) != 1:
        raise BenchmarkError("cannot read the interpreter's module path separator")
    return lines[1]


def lua_startup_environment(identity: str, lua_path: str, c_path: str) -> dict[str, str]:
    """Set path variables using the selected runtime's startup precedence."""
    version = re.search(r"Lua (5\.[1-5])", identity)
    if "luajit" in identity.lower() or (version and version.group(1) == "5.1"):
        return {"LUA_PATH": lua_path, "LUA_CPATH": c_path}
    if version is None:
        raise BenchmarkError(f"unsupported runtime identity for path setup: {identity}")
    suffix = version.group(1).replace(".", "_")
    return {f"LUA_PATH_{suffix}": lua_path, f"LUA_CPATH_{suffix}": c_path}


def payload_hashes(cli: Path) -> dict[str, str]:
    root = cli.parent.parent
    paths = [cli, cli.parent / "require-lens.py", root / "build" / "require-lens.lua",
             root / "build" / "compile-probe.lua", root / "build" / "source-deps.lua",
             root / "src" / "diagnostics.lua"]
    return {path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
            for path in paths if path.is_file()}


def source_metadata(env: dict[str, str]) -> dict:
    revision = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"],
                              env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              timeout=10, check=False)
    status = subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain"],
                            env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            timeout=10, check=False)
    return {
        "revision": revision.stdout.decode("ascii", "replace").strip()
        if revision.returncode == 0 else None,
        "working_tree_clean": status.returncode == 0 and not status.stdout,
    }


def baseline_probe_status(returncode: int, stderr: bytes) -> str:
    if returncode == 0:
        return "supported"
    if b"unsupported runtime" in stderr:
        return "unsupported"
    detail = stderr.decode("utf-8", "replace")[-1000:]
    raise BenchmarkError(f"v1.0.0 baseline probe failed (exit {returncode})\n{detail}")


def make_fixture(root: Path, name: str, value: int = 1) -> Path:
    path = root / f"{name}.lua"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"return {{ value = {value} }}\n", encoding="utf-8")
    return path


def safe_extract_git_archive(data: bytes, destination: Path) -> None:
    if len(data) > ARCHIVE_LIMIT:
        raise BenchmarkError("v1.0.0 source archive exceeds the 64 MiB extraction limit")
    try:
        _extract_git_archive(data, destination)
    except (OSError, tarfile.TarError) as exc:
        raise BenchmarkError("v1.0.0 source archive is invalid or could not be extracted") from exc


def _extract_git_archive(data: bytes, destination: Path) -> None:
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
        members = []
        for member in archive:
            members.append(member)
            if len(members) > ARCHIVE_MEMBER_LIMIT:
                raise BenchmarkError("v1.0.0 archive contains more than 10000 entries")
        total = 0
        for member in members:
            name = PurePosixPath(member.name)
            if (not name.parts or name.is_absolute() or ".." in name.parts
                    or member.issym() or member.islnk()):
                raise BenchmarkError("v1.0.0 archive contains an unsafe path or link")
            if not (member.isdir() or member.isfile()):
                raise BenchmarkError("v1.0.0 archive contains an unsupported entry")
            total += member.size
            if total > ARCHIVE_LIMIT:
                raise BenchmarkError("v1.0.0 extracted files exceed the 64 MiB limit")
        for member in members:
            target = destination.joinpath(*PurePosixPath(member.name).parts)
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            source = archive.extractfile(member)
            if source is None:
                raise BenchmarkError("v1.0.0 archive contains an unreadable regular file")
            with source, target.open("xb") as output:
                remaining = member.size
                while remaining:
                    chunk = source.read(min(1024 * 1024, remaining))
                    if not chunk:
                        raise BenchmarkError("v1.0.0 archive contains a truncated file")
                    output.write(chunk)
                    remaining -= len(chunk)
            target.chmod(0o755 if member.mode & 0o111 else 0o644)


def previous_release_cli(root: Path, lua: Path, env: dict[str, str],
                         timeout: float) -> Optional[Path]:
    has_tag = subprocess.run(["git", "-C", str(ROOT), "cat-file", "-e", "v1.0.0^{commit}"],
                             env=env,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             timeout=10, check=False)
    if has_tag.returncode != 0:
        return None
    archive = subprocess.run(["git", "-C", str(ROOT), "archive", "--format=tar", "v1.0.0"],
                             env=env,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             timeout=30, check=False)
    if archive.returncode != 0:
        raise BenchmarkError("cannot read local v1.0.0 tag for the baseline")
    destination = root / "previous-v1.0.0"
    destination.mkdir()
    safe_extract_git_archive(archive.stdout, destination)
    build = subprocess.run(["make", "-C", str(destination), "build", f"LUA={lua}"],
                           env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, check=False)
    if build.returncode != 0:
        message = build.stderr.decode("utf-8", "replace")[-1000:]
        raise BenchmarkError(f"could not build v1.0.0 for comparison\n{message}")
    launcher = destination / "bin" / "require-lens"
    if not launcher.is_file():
        raise BenchmarkError("v1.0.0 archive has no CLI launcher")
    return launcher


def percentile(values: list[float], percentile_value: float) -> float:
    ordered = sorted(values)
    index = max(0, math.ceil(percentile_value * len(ordered)) - 1)
    return ordered[index]


def measure(name: str, operation, repetitions: int,
            operations_per_sample: int = 1) -> dict:
    operation(False)  # warm page cache and command lookup; reported samples are fresh processes
    elapsed: list[float] = []
    output_sizes: list[int] = []
    details: list[dict] = []
    for _ in range(repetitions):
        started = time.perf_counter()
        sample = operation(False)
        elapsed.append((time.perf_counter() - started) * 1000)
        output_sizes.append(sample.get("output_bytes", 0))
        if sample.get("detail") is not None:
            details.append(sample["detail"])
    memory_sample = operation(True)
    result = {
        "name": name,
        "samples": repetitions,
        "operations_per_sample": operations_per_sample,
        "min_ms": round(min(elapsed), 3),
        "median_ms": round(statistics.median(elapsed), 3),
        "p95_ms": round(percentile(elapsed, 0.95), 3),
        "max_ms": round(max(elapsed), 3),
        "median_ms_per_operation": round(statistics.median(elapsed) / operations_per_sample, 3),
        "median_output_bytes": int(statistics.median(output_sizes)),
        "peak_rss_kib": memory_sample.get("peak_rss_kib"),
        "sampled_tree_rss_kib": memory_sample.get("sampled_tree_rss_kib"),
        "observed_descendants": memory_sample.get("observed_descendants"),
    }
    if details:
        keys = details[0].keys()
        result["median_details"] = {
            key: round(statistics.median(float(item[key]) for item in details), 3)
            if isinstance(details[0][key], (int, float)) else details[-1][key]
            for key in keys
        }
    return result


def compare_basic(cli_before: Path, cli_after: Path, lua: Path, work: Path,
                  env: dict[str, str], repetitions: int, timeout: float) -> dict:
    module_path = make_fixture(work / "modules", "bench_target")
    env = {**env, "LUA_PATH": str(module_path.parent / "?.lua"), "LUA_CPATH": str(work / "?.so")}
    trace = work / "tool-invocations"
    wrappers = work / "tools"
    wrappers.mkdir()
    for name in ("timeout", "stat", "readelf", "head"):
        wrapper = wrappers / name
        wrapper.write_text("#!/bin/sh\n" + f"printf '%s\\n' {name} >> \"$RL_BENCH_TRACE\"\n"
                           + f'exec /usr/bin/{name} "$@"\n', encoding="ascii")
        wrapper.chmod(0o755)

    def run(cli, profile=False):
        observed = {}
        if profile:
            trace.write_bytes(b"")
        run_env = {**env, "RL_BENCH_TRACE": str(trace),
                   "REQUIRE_LENS_TOOL_PATH": str(wrappers)} if profile else env
        start = time.perf_counter_ns()
        _, direct_rss, output = run_command([str(cli), "--lua", str(lua), "--format", "json", "bench_target"],
                                   env=run_env, cwd=work, timeout=timeout,
                                   collect_rss=profile, observations=observed)
        elapsed = (time.perf_counter_ns() - start) / 1_000_000
        report = json.loads(output)
        if report.get("outcome") != "located" or report.get("selected", {}).get("path") != str(module_path):
            raise BenchmarkError("CLI did not select the benchmark source file")
        if profile:
            observed["direct_rss_kib"] = direct_rss
            names = trace.read_text(encoding="ascii").splitlines()
            observed["tool_invocations"] = {name: names.count(name) for name in sorted(set(names))}
        return elapsed, observed

    launchers = {"before": cli_before, "after": cli_after}
    payloads = {key: payload_hashes(cli) for key, cli in launchers.items()}
    samples = {key: [] for key in launchers}
    for cli in launchers.values():
        run(cli)
    for index in range(repetitions):
        for key in (("before", "after") if index % 2 == 0 else ("after", "before")):
            elapsed, _ = run(launchers[key])
            samples[key].append(round(elapsed, 3))
    variants = {}
    for key, cli in launchers.items():
        _, profile = run(cli, True)
        if payload_hashes(cli) != payloads[key]:
            raise BenchmarkError("launcher or payload changed during the paired benchmark")
        variants[key] = {"samples_ms": samples[key], "median_ms": statistics.median(samples[key]),
                         "p95_ms": percentile(samples[key], .95), "profile": profile,
                         "payload_sha256": payloads[key]}
    return {"schema_version": 1, "case": "paired_basic_source_resolution",
            "measured_at_utc": datetime.now(timezone.utc).isoformat(),
            "host": {"system": platform.system(), "machine": platform.machine(),
                     "kernel": platform.release(), "python": platform.python_version()},
            "runtime": lua_version(lua, env, work), "pairs": repetitions,
            "order": "alternating AB, BA after one warm-up per launcher",
            "profile": "separate untimed run using wrappers around /usr/bin tools; RSS and "
                       "descendant counts are sampled and include instrumentation",
            "median_paired_difference_ms": round(statistics.median(
                a - b for a, b in zip(samples["after"], samples["before"])), 3),
            "variants": variants}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lua", required=True, type=Path,
                        help="absolute path to a trusted standalone Lua interpreter")
    parser.add_argument("--repetitions", type=int, default=7,
                        help="measured samples per case (default: 7; minimum: 3)")
    parser.add_argument("--timeout", type=float, default=45,
                        help="per-process timeout in seconds (default: 45)")
    parser.add_argument("--compare-cli", type=Path,
                        help="compare a trusted earlier launcher with this build in alternating pairs")
    parser.add_argument("--format", choices=("text", "json"), default="text")
    parser.add_argument("--output", type=Path, help="write JSON results to this file")
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        parser.error("the benchmark suite currently requires Linux")
    if args.repetitions < 3 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--repetitions must be at least 3 and --timeout must be positive")
    if not args.lua.is_absolute():
        parser.error("--lua must be an absolute path")
    lua = args.lua.resolve(strict=True)
    if not os.access(lua, os.X_OK):
        parser.error("--lua must name an executable trusted interpreter")
    if not CLI.is_file() or not (ROOT / "build" / "require-lens.lua").is_file():
        parser.error("run `make build` before benchmarking")

    env = clean_environment()
    with tempfile.TemporaryDirectory(prefix="require-lens-bench-") as temporary:
        work = Path(temporary)
        if args.compare_cli:
            report = compare_basic(args.compare_cli.resolve(strict=True), CLI, lua, work, env,
                                   args.repetitions, args.timeout)
            encoded = json.dumps(report, indent=2, sort_keys=True) + "\n"
            if args.output:
                args.output.write_text(encoded, encoding="utf-8")
            if args.format == "json":
                sys.stdout.write(encoded)
            else:
                print("Paired basic source resolution (median ms):")
                for name, variant in report["variants"].items():
                    print(f"{name}: {variant['median_ms']:.3f}")
            return 0
        payload = payload_hashes(CLI)
        lua_identity = lua_version(lua, env, work)
        path_list_separator = lua_path_list_separator(lua, env, work)
        cli_version = subprocess.run([str(CLI), "--version"], cwd=work, env=env,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     timeout=10, check=False)
        if cli_version.returncode != 0:
            raise BenchmarkError("cannot run the built Require Lens launcher")
        cli_identity = cli_version.stdout.decode("utf-8", "replace").strip()

        empty = work / "empty"
        empty.mkdir()
        base_modules = work / "modules"
        make_fixture(base_modules, "bench_target", 17)
        base_lua_path = str(base_modules / "?.lua")
        base_c_path = str(empty / "?.so")

        def cli_command(launcher: Path, module: str, lua_path: str,
                        c_path: str, extra: tuple[str, ...] = ()) -> list[str]:
            return [str(launcher), "--lua", str(lua), "--format", "json", *extra, module]

        def cli_operation(commands: list[tuple[list[str], dict[str, str], tuple[int, ...]]],
                          collect_rss: bool = False):
            output_bytes, rss_peak, tree_peak, descendants = 0, None, None, 0
            for command, overrides, accepted in commands:
                command_env = {**env, **overrides}
                observed = {}
                size, rss, _ = run_command(command, env=command_env, cwd=work,
                                           timeout=args.timeout,
                                           collect_rss=collect_rss,
                                           expected=accepted, observations=observed)
                if observed.get("sampled_tree_rss_kib") is not None:
                    tree_peak = max(tree_peak or 0, observed["sampled_tree_rss_kib"])
                descendants += observed.get("observed_descendants", 0)
                output_bytes += size
                if rss is not None:
                    rss_peak = max(rss_peak or 0, rss)
            return {"output_bytes": output_bytes, "peak_rss_kib": rss_peak,
                    "sampled_tree_rss_kib": tree_peak, "observed_descendants": descendants}

        def one_cli(launcher: Path, module: str, lua_path: str, c_path: str,
                    extra: tuple[str, ...] = (), accepted: tuple[int, ...] = (0,),
                    collect_rss: bool = False):
            command = cli_command(launcher, module, lua_path, c_path, extra)
            return cli_operation([(command, {"LUA_PATH": lua_path, "LUA_CPATH": c_path}, accepted)],
                                 collect_rss=collect_rss)

        cases: list[dict] = []
        cases.append(measure("basic_static_resolution",
                             lambda collect_rss: one_cli(CLI, "bench_target", base_lua_path,
                                                         base_c_path, collect_rss=collect_rss),
                             args.repetitions))

        baseline_code = (
            "local p,e=package.searchpath('bench_target',package.path); "
            "if not p then io.stderr:write(e or 'not found'); os.exit(1) end; "
            "io.write(p,'\\n')"
        )
        baseline_probe = subprocess.run([str(lua), "-e", baseline_code], cwd=work,
                                        env={**env, "LUA_PATH": base_lua_path,
                                             "LUA_CPATH": base_c_path},
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                        timeout=10, check=False)
        if baseline_probe.returncode == 0:
            def searchpath_operation(collect_rss: bool):
                command = [str(lua), "-e", baseline_code]
                return cli_operation([(command, {"LUA_PATH": base_lua_path,
                                                 "LUA_CPATH": base_c_path}, (0,))],
                                     collect_rss=collect_rss)
            cases.append(measure("package_searchpath_baseline", searchpath_operation,
                                 args.repetitions))
        else:
            cases.append({"name": "package_searchpath_baseline", "status": "unavailable",
                          "reason": "this Lua build does not provide package.searchpath"})

        long_root = work / "long-path"
        long_parts = []
        for index in range(48):
            directory = long_root / f"dir-{index:02d}"
            directory.mkdir(parents=True)
            long_parts.append(str(directory / "?.lua"))
        last = long_root / "dir-47"
        make_fixture(last, "long_target", 23)
        long_path = path_list_separator.join(long_parts)
        cases.append(measure("long_search_path_48_templates",
                             lambda collect_rss: one_cli(CLI, "long_target", long_path,
                                                         base_c_path, collect_rss=collect_rss),
                             args.repetitions))

        repeated_path = path_list_separator.join([base_lua_path] * 32)
        cases.append(measure("repeated_missing_candidates_32_templates",
                             lambda collect_rss: one_cli(CLI, "never_installed", repeated_path,
                                                         base_c_path, accepted=(1,),
                                                         collect_rss=collect_rss),
                             args.repetitions))

        many_modules = work / "many-modules"
        names = [f"bench_check_{index}" for index in range(5)]
        for index, name in enumerate(names):
            make_fixture(many_modules, name, index)
        many_path = str(many_modules / "?.lua")
        multi_commands = [
            (cli_command(CLI, name, many_path, base_c_path),
             {"LUA_PATH": many_path, "LUA_CPATH": base_c_path}, (0,))
            for name in names
        ]
        cases.append(measure("five_separate_module_checks",
                             lambda collect_rss: cli_operation(multi_commands, collect_rss),
                             args.repetitions, operations_per_sample=len(names)))

        batch = [str(CLI), "--lua", str(lua), "--format", "json", "--modules", *names]
        cases.append(measure("five_module_batch",
                             lambda collect_rss: cli_operation(
                                 [(batch, {"LUA_PATH": many_path, "LUA_CPATH": base_c_path}, (0,))],
                                 collect_rss), args.repetitions, operations_per_sample=len(names)))

        snap_code = work / "snapshot.lua"
        snap_code.write_text(
            "local rl=dofile(arg[1]); local environment={LUA_PATH=false,LUA_CPATH=false}; "
            "local version=_VERSION:match('Lua%s+(%d+%.%d+)'); "
            "local minor=version and version:match('%.(%d+)$'); "
            "if package.loaded.jit or version=='5.1' then "
            "environment.LUA_PATH=arg[3]; environment.LUA_CPATH=arg[4] "
            "else environment['LUA_PATH_5_'..minor]=arg[3]; "
            "environment['LUA_CPATH_5_'..minor]=arg[4] end; "
            "local snapshot=assert(rl.snapshot_context_json("
            "{cwd=arg[2],environment=environment})); "
            "io.write(snapshot)\n", encoding="utf-8")
        snapshot_a, snapshot_b = work / "before.json", work / "after.json"
        for destination, path_value in ((snapshot_a, base_lua_path),
                                        (snapshot_b, str(many_modules / "?.lua"))):
            context_env = lua_startup_environment(lua_identity, path_value, base_c_path)
            size, _, data = run_command([str(lua), str(snap_code), str(DIAGNOSTICS),
                                         str(work), path_value, base_c_path],
                                        env={**env, **context_env}, cwd=work, timeout=args.timeout,
                                        )
            if size == 0:
                raise BenchmarkError("snapshot fixture produced empty JSON")
            destination.write_bytes(data)
        compare_command = [str(CLI), "--lua", str(lua), "--compare-snapshots",
                           str(snapshot_a), str(snapshot_b), "--format", "json"]
        cases.append(measure("environment_snapshot_comparison",
                             lambda collect_rss: cli_operation([(compare_command, {}, (1,))],
                                                               collect_rss),
                             args.repetitions))

        trace_modules = work / "trace-modules"
        trace_count = 24
        for index in range(1, trace_count + 1):
            make_fixture(trace_modules, f"trace_mod_{index:02d}", index)
        trace_path = str(trace_modules / "?.lua")
        trace_script = work / "trace.lua"
        trace_script.write_text(
            "local mode=arg[1]; local count=tonumber(arg[2]); "
            "package.path=arg[3]; local rl=nil; "
            "if mode=='load-trace' then rl=dofile(arg[4]); "
            "assert(rl.enable_load_trace()) end; "
            "local start=os.clock(); "
            "for i=1,count do require(string.format('trace_mod_%02d',i)) end; "
            "local elapsed=os.clock()-start; local events=0; "
            "if rl then events=#rl.events(); rl.disable_trace() end; "
            "io.write(string.format('%.9f,%d\\n',elapsed,events))\n",
            encoding="utf-8")

        def trace_operation(mode: str, collect_rss: bool = False):
            command = [str(lua), str(trace_script), mode, str(trace_count), trace_path,
                       str(DIAGNOSTICS)]
            command_env = {**env, "LUA_PATH": trace_path, "LUA_CPATH": base_c_path}
            observed = {}
            size, rss, output = run_command(command, env=command_env, cwd=work,
                                            timeout=args.timeout, collect_rss=collect_rss,
                                            observations=observed)
            fields = output.decode("ascii", "strict").strip().split(",")
            return {"output_bytes": size, "peak_rss_kib": rss, **observed,
                    "detail": {"module_load_cpu_ms": round(float(fields[0]) * 1000, 3),
                               "trace_events": int(fields[1])}}

        cases.append(measure("source_require_plain_24_modules",
                             lambda collect_rss: trace_operation("plain", collect_rss),
                             args.repetitions))
        cases.append(measure("source_require_with_load_trace_24_modules",
                             lambda collect_rss: trace_operation("load-trace", collect_rss),
                             args.repetitions))

        graph_root = work / "graph"
        graph_path = str(graph_root / "?.lua")
        make_fixture(graph_root, "graph_root", 0)
        (graph_root / "graph_root.lua").write_text(
            "".join(f"require('graph_{index:02d}')\n" for index in range(24)),
            encoding="utf-8")
        for index in range(24):
            children = [index + 1, index + 2]
            source = "".join(
                f"require('graph_{child:02d}')\n" for child in children if child < 24
            )
            (graph_root / f"graph_{index:02d}.lua").write_text(source or "return true\n",
                                                               encoding="utf-8")
        cases.append(measure("recursive_dependency_graph_large_report",
                             lambda collect_rss: one_cli(
                                 CLI, "graph_root", graph_path, base_c_path,
                                 ("--dependency-graph-depth", "3"), collect_rss=collect_rss),
                             args.repetitions))

        compiler = shutil.which("cc") or shutil.which("gcc")
        include = lua.parent.parent / "include"
        if "luajit" in lua_identity.lower() and (include / "luajit-2.1").is_dir():
            include = include / "luajit-2.1"
        native_cases: list[dict] = []
        if compiler is None or not (include / "lua.h").is_file() or shutil.which("readelf") is None:
            reason = "native benchmarks need a C compiler, matching Lua headers, and GNU readelf"
            for case_name in ("native_symbol_inspection", "embedded_dependency_candidates",
                              "large_native_binary_16MiB", "native_dependency_graph"):
                native_cases.append({"name": case_name, "status": "unavailable", "reason": reason})
            cases.extend(native_cases)
        else:
            native_root = work / "native"
            deps = native_root / "deps"
            deps.mkdir(parents=True)
            symbol_root = work / "native-symbols"
            symbol_root.mkdir()
            symbol_source = symbol_root / "module.c"
            symbol_source.write_text(
                '#include "lua.h"\n'
                'int luaopen_bench_symbols(lua_State *L) { (void)L; return 0; }\n',
                encoding="ascii")
            symbol_module = symbol_root / "bench_symbols.so"
            subprocess.run([compiler, "-shared", "-fPIC", "-I", str(include),
                            str(symbol_source), "-o", str(symbol_module)],
                           check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=args.timeout)
            symbol_path = str(symbol_root / "?.so")
            symbol_env = {"LUA_PATH": base_lua_path, "LUA_CPATH": symbol_path}
            symbol_cmd = cli_command(CLI, "bench_symbols", base_lua_path, symbol_path)
            cases.append(measure("native_symbol_inspection",
                                 lambda collect_rss: cli_operation(
                                     [(symbol_cmd, symbol_env, (0,))], collect_rss),
                                 args.repetitions))

            dependency_source = native_root / "dependency.c"
            dependency_source.write_text("int bench_dependency(void) { return 9; }\n",
                                         encoding="ascii")
            dependency_library = deps / "libbenchdep.so"
            subprocess.run([compiler, "-shared", "-fPIC", str(dependency_source),
                            "-Wl,-soname,libbenchdep.so", "-o", str(dependency_library)],
                           check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=args.timeout)
            module_source = native_root / "module.c"
            module_source.write_text(
                '#include "lua.h"\nextern int bench_dependency(void);\n'
                'int luaopen_bench_native(lua_State *L) { (void)L; return bench_dependency(); }\n',
                encoding="ascii")
            native_module = native_root / "bench_native.so"
            subprocess.run([compiler, "-shared", "-fPIC", "-I", str(include),
                            str(module_source), "-L", str(deps), "-Wl,--no-as-needed",
                            "-lbenchdep", "-Wl,-rpath,$ORIGIN/deps", "-o", str(native_module)],
                           check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=args.timeout)
            native_path = str(native_root / "?.so")
            native_env = {"LUA_PATH": base_lua_path, "LUA_CPATH": native_path}
            native_cmd = cli_command(CLI, "bench_native", base_lua_path, native_path)
            cases.append(measure("embedded_dependency_candidates",
                                 lambda collect_rss: cli_operation(
                                     [(native_cmd, native_env, (0,))], collect_rss),
                                 args.repetitions))
            native_graph = cli_command(CLI, "bench_native", base_lua_path, native_path,
                                       extra=("--native-dependencies",))
            cases.append(measure("native_dependency_graph",
                                 lambda collect_rss: cli_operation(
                                     [(native_graph, native_env, (0,))], collect_rss),
                                 args.repetitions))
            large_root = work / "large-native"
            large_root.mkdir()
            large_module = large_root / "bench_native.so"
            shutil.copyfile(native_module, large_module)
            os.truncate(large_module, 16 * 1024 * 1024)
            large_path = str(large_root / "?.so")
            large_cmd = cli_command(CLI, "bench_native", base_lua_path, large_path)
            cases.append(measure("large_native_binary_16MiB",
                                 lambda collect_rss: cli_operation(
                                     [(large_cmd, {"LUA_PATH": base_lua_path,
                                                   "LUA_CPATH": large_path}, (0,))],
                                     collect_rss),
                                 args.repetitions))

        baseline_cli = previous_release_cli(work, lua, env, args.timeout)
        if baseline_cli is not None:
            baseline_command = cli_command(baseline_cli, "bench_target",
                                           base_lua_path, base_c_path)
            baseline_probe = subprocess.run(
                baseline_command, cwd=work,
                env={**env, "LUA_PATH": base_lua_path, "LUA_CPATH": base_c_path},
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                timeout=args.timeout, check=False)
            if len(baseline_probe.stdout) > OUTPUT_LIMIT or len(baseline_probe.stderr) > OUTPUT_LIMIT:
                raise BenchmarkError("v1.0.0 baseline probe exceeded the output limit")
            baseline_status = baseline_probe_status(baseline_probe.returncode,
                                                    baseline_probe.stderr)
            if baseline_status == "supported":
                cases.append(measure("previous_v1.0.0_basic_resolution",
                                     lambda collect_rss: one_cli(
                                         baseline_cli, "bench_target", base_lua_path,
                                         base_c_path, collect_rss=collect_rss),
                                     args.repetitions))
            else:
                cases.append({"name": "previous_v1.0.0_basic_resolution",
                              "status": "unavailable",
                              "reason": "v1.0.0 does not support this Lua runtime"})
        else:
            cases.append({"name": "previous_v1.0.0_basic_resolution",
                          "status": "unavailable",
                          "reason": "local v1.0.0 git tag is not available"})

        if payload_hashes(CLI) != payload:
            raise BenchmarkError("launcher or payload changed during the benchmark")
        report = {
            "schema_version": 2, "payload_sha256": payload,
            "measured_at_utc": datetime.now(timezone.utc).isoformat(),
            "version": VERSION,
            "source": source_metadata(env),
            "runtime": lua_identity,
            "cli": cli_identity,
            "host": {"system": platform.system(), "machine": platform.machine(),
                     "kernel": platform.release(), "python": platform.python_version()},
            "configuration": {"repetitions": args.repetitions, "warmup_samples": 1,
                              "timeout_seconds": args.timeout,
                              "rss_measurement": "separate 2ms sampling of direct VmHWM and process-tree VmRSS",
                              "compiler": Path(compiler).name if compiler else None},
            "notes": [
                "Wall time includes fresh process startup; RSS is collected in a separate pass and does not affect timings.",
                "Process-tree RSS sums sampled resident sizes, including shared pages; short-lived descendants can be missed. It is not an exact memory peak.",
                "Filesystem caches are warmed once per case; each measured Lua/CLI process is fresh.",
                "The comparison baseline is the local v1.0.0 git tag, not a hosted release artifact.",
                "Tracing benchmarks execute only generated local Lua fixtures.",
                "The five-module cases use separate invocations and one batch, respectively.",
            ],
            "cases": cases,
        }
        encoded = json.dumps(report, indent=2, sort_keys=True) + "\n"
        if args.output:
            args.output.write_text(encoded, encoding="utf-8")
        if args.format == "json":
            sys.stdout.write(encoded)
        else:
            print(f"Require Lens {VERSION} performance run")
            print(f"Runtime: {lua_identity}; host: {platform.machine()} Linux; samples: {args.repetitions}")
            print("\ncase                                              median ms   p95 ms  output bytes  peak RSS KiB")
            for case in cases:
                if case.get("status") == "unavailable":
                    print(f"{case['name']:<48} unavailable: {case['reason']}")
                    continue
                rss = str(case["peak_rss_kib"]) if case["peak_rss_kib"] is not None else "n/a"
                print(f"{case['name']:<48} {case['median_ms']:>9.3f} {case['p95_ms']:>8.3f}"
                      f" {case['median_output_bytes']:>13} {rss:>13}")
            print("\nFull JSON includes tool/runtime identity, sample counts and measurement limits.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BenchmarkError as exc:
        print(f"benchmark: {exc}", file=sys.stderr)
        raise SystemExit(2)
