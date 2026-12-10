#!/usr/bin/env python3
"""Unit tests for the bounded Linux benchmark harness."""
import io
import os
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import benchmark


class BenchmarkTests(unittest.TestCase):
    def test_percentile_uses_nearest_rank(self):
        self.assertEqual(benchmark.percentile([4, 1, 3, 2], 0.95), 4)

    def test_startup_environment_follows_lua_version_precedence(self):
        path, cpath = "/modules/?.lua", "/modules/?.so"
        self.assertEqual(benchmark.lua_startup_environment("Lua 5.1", path, cpath),
                         {"LUA_PATH": path, "LUA_CPATH": cpath})
        self.assertEqual(benchmark.lua_startup_environment("Lua 5.4.8", path, cpath),
                         {"LUA_PATH_5_4": path, "LUA_CPATH_5_4": cpath})
        self.assertEqual(benchmark.lua_startup_environment("LuaJIT 2.1", path, cpath),
                         {"LUA_PATH": path, "LUA_CPATH": cpath})

    def test_baseline_compatibility_is_reported_as_unavailable(self):
        self.assertEqual(benchmark.baseline_probe_status(0, b""), "supported")
        self.assertEqual(benchmark.baseline_probe_status(2, b"unsupported runtime"),
                         "unsupported")
        with self.assertRaisesRegex(benchmark.BenchmarkError, "exit 1"):
            benchmark.baseline_probe_status(1, b"unexpected baseline failure")

    def test_clean_environment_drops_injection_variables(self):
        with mock.patch.dict(os.environ, {
            "PATH": "/trusted/bin", "LUA_INIT": "malicious.lua",
            "LUA_PATH": "unexpected", "LD_PRELOAD": "inject.so",
            "PYTHONPATH": "/unexpected", "HOME": "/tmp/home",
        }, clear=True):
            result = benchmark.clean_environment()
        self.assertEqual(result["PATH"], "/trusted/bin")
        self.assertEqual(result["HOME"], "/tmp/home")
        for name in ("LUA_INIT", "LUA_PATH", "LD_PRELOAD", "PYTHONPATH"):
            self.assertNotIn(name, result)

    def test_run_command_returns_bounded_output(self):
        with tempfile.TemporaryDirectory() as temp:
            size, peak_rss, output = benchmark.run_command(
                [sys.executable, "-c", "print('ok')"], env=os.environ.copy(),
                cwd=Path(temp), timeout=2)
        self.assertEqual((size, output.strip()), (3, b"ok"))
        self.assertIsNone(peak_rss)

    def test_run_command_collects_rss_separately(self):
        with tempfile.TemporaryDirectory() as temp:
            _, peak_rss, _ = benchmark.run_command(
                [sys.executable, "-c", "import time; time.sleep(0.05)"],
                env=os.environ.copy(), cwd=Path(temp), timeout=2, collect_rss=True)
        self.assertIsInstance(peak_rss, int)
        self.assertGreater(peak_rss, 0)

    def test_sampled_memory_includes_child(self):
        with tempfile.TemporaryDirectory() as temp:
            observed = {}
            code = "import subprocess; subprocess.run(['/bin/sleep', '0.12'], check=True)"
            benchmark.run_command([sys.executable, "-c", code], env=os.environ.copy(),
                                  cwd=Path(temp), timeout=3, collect_rss=True,
                                  observations=observed)
            self.assertGreaterEqual(observed["observed_descendants"], 1)
            self.assertGreater(observed["sampled_tree_rss_kib"], 0)

    def test_exit_wait_without_pidfd(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(
                os, "pidfd_open", side_effect=OSError, create=True):
            size, _, data = benchmark.run_command(
                [sys.executable, "-c", "print('done')"], cwd=Path(temp),
                env=os.environ.copy(), timeout=2)
            self.assertEqual((size, data), (5, b"done\n"))

    def test_exit_wait_after_early_stream_close(self):
        with tempfile.TemporaryDirectory() as temp, self.assertRaisesRegex(
                benchmark.BenchmarkError, "timed out"):
            benchmark.run_command(
                [sys.executable, "-c", "import os,time;os.close(1);os.close(2);time.sleep(2)"],
                cwd=Path(temp), env=os.environ.copy(), timeout=.08)

    def test_stderr_has_an_independent_output_limit(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(benchmark, "OUTPUT_LIMIT", 5):
            with self.assertRaisesRegex(benchmark.BenchmarkError, "output limit"):
                benchmark.run_command(
                    [sys.executable, "-c", "import os;os.write(2,b'123456')"],
                    cwd=Path(temp), env=os.environ.copy(), timeout=2)

    def test_measure_excludes_rss_pass_from_timing_samples(self):
        observed = []

        def operation(collect_rss):
            observed.append(collect_rss)
            return {"output_bytes": 1,
                    "peak_rss_kib": 12 if collect_rss else None}

        result = benchmark.measure("unit", operation, 3)
        self.assertEqual(observed, [False, False, False, False, True])
        self.assertEqual(result["peak_rss_kib"], 12)
        self.assertEqual(result["median_output_bytes"], 1)

    def test_run_command_terminates_output_overflow(self):
        original = benchmark.OUTPUT_LIMIT
        benchmark.OUTPUT_LIMIT = 64
        try:
            with tempfile.TemporaryDirectory() as temp:
                with self.assertRaisesRegex(benchmark.BenchmarkError, "output limit"):
                    benchmark.run_command(
                        [sys.executable, "-c",
                         "import sys; sys.stdout.buffer.write(b'x'*10000000)"],
                        env=os.environ.copy(), cwd=Path(temp), timeout=2,
                        )
        finally:
            benchmark.OUTPUT_LIMIT = original

    def test_run_command_terminates_timeout(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(benchmark.BenchmarkError, "timed out"):
                benchmark.run_command(
                    [sys.executable, "-c", "import time; time.sleep(2)"],
                    env=os.environ.copy(), cwd=Path(temp), timeout=0.05)

    def test_run_command_cleans_up_process_group_children(self):
        with tempfile.TemporaryDirectory() as temp:
            marker = Path(temp) / "child-finished"
            child_code = "import time; time.sleep(0.5); open(%r,'w').close()" % str(marker)
            code = "import subprocess,sys; subprocess.Popen([sys.executable,'-c',%r])" % child_code
            benchmark.run_command([sys.executable, "-c", code], env=os.environ.copy(),
                                  cwd=Path(temp), timeout=2)
            import time
            time.sleep(0.6)
            self.assertFalse(marker.exists())

    def test_safe_extract_accepts_regular_file(self):
        archive_data = io.BytesIO()
        with tarfile.open(fileobj=archive_data, mode="w") as archive:
            payload = b"source"
            entry = tarfile.TarInfo("project/README.md")
            entry.size = len(payload)
            archive.addfile(entry, io.BytesIO(payload))
            script = tarfile.TarInfo("project/build.sh")
            script.size = 0
            script.mode = 0o100755
            archive.addfile(script, io.BytesIO(b""))
        with tempfile.TemporaryDirectory() as temp:
            destination = Path(temp)
            benchmark.safe_extract_git_archive(archive_data.getvalue(), destination)
            self.assertEqual((destination / "project/README.md").read_bytes(), b"source")
            self.assertTrue(os.access(destination / "project/build.sh", os.X_OK))

    def test_safe_extract_rejects_traversal(self):
        archive_data = io.BytesIO()
        with tarfile.open(fileobj=archive_data, mode="w") as archive:
            entry = tarfile.TarInfo("../outside")
            entry.size = 1
            archive.addfile(entry, io.BytesIO(b"x"))
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(benchmark.BenchmarkError, "unsafe path"):
                benchmark.safe_extract_git_archive(archive_data.getvalue(), Path(temp))

    def test_safe_extract_rejects_symlink(self):
        archive_data = io.BytesIO()
        with tarfile.open(fileobj=archive_data, mode="w") as archive:
            entry = tarfile.TarInfo("project/link")
            entry.type = tarfile.SYMTYPE
            entry.linkname = "../../outside"
            archive.addfile(entry)
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(benchmark.BenchmarkError, "unsafe path"):
                benchmark.safe_extract_git_archive(archive_data.getvalue(), Path(temp))

    def test_safe_extract_rejects_truncated_archive(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(benchmark.BenchmarkError, "archive is invalid"):
                benchmark.safe_extract_git_archive(b"not a tar archive", Path(temp))


if __name__ == "__main__":
    unittest.main()
