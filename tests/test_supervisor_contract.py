"""Check the supervisor contract through a selected portable launcher."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch


def load_file(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def verify_windows(launcher, lua, root, startup, marker, run):
    import ctypes as C
    from ctypes import wintypes as W

    job = load_file("tested_job", launcher.with_name("windows_job.py"))
    launch = load_file("tested_launch", launcher)
    bare = root / "require-lens.py"
    bare.write_bytes(launcher.read_bytes())
    uninstalled = load_file("without_job_helper", bare)
    try:
        uninstalled.supervised([sys.executable, "-I", "-S", "-c",
                                "import pathlib,sys;pathlib.Path(sys.argv[1]).touch()", str(marker)],
                               os.environ, 5)
    except uninstalled.ObservationError:
        pass
    else:
        raise AssertionError("missing Windows supervisor did not fail closed")
    assert not marker.exists()
    for args in (["--snapshot"], ["--probe-searchers", "math"], ["--trace-load", "math"]):
        child = run([*args, "--format", "json", "--startup", str(startup)])
        assert child.returncode == 0 and not child.stderr and marker.is_file(), child.stderr
        result = json.loads(child.stdout)
        assert result.get("outcome", "snapshot") in ("returned", "already-loaded", "snapshot")
        marker.unlink()
    result = run(["--doctor", "--format", "json"])
    assert result.returncode == 0 and json.loads(result.stdout)["outcome"] == "available"
    result = run(["--modules", "math", "--format", "json"])
    assert result.returncode == 0 and json.loads(result.stdout)["operation"] == "inspect-modules"

    startup.write_text('io.stderr:write("private text"); error("private failure")', encoding="ascii")
    failed = run(["--snapshot", "--startup", str(startup), "--redact"])
    assert failed.returncode == 2 and not failed.stdout and b"private" not in failed.stderr

    check = root / "limits.py"
    check.write_text(
        "import ctypes as C, importlib.util, json, subprocess, sys\n"
        "from ctypes import wintypes as W\n"
        "spec=importlib.util.spec_from_file_location('job', sys.argv[1])\n"
        "job=importlib.util.module_from_spec(spec); spec.loader.exec_module(job)\n"
        "k=job.kernel_api(); k.GetCurrentProcess.restype=W.HANDLE; inside=W.BOOL()\n"
        "assert k.IsProcessInJob(k.GetCurrentProcess(), None, C.byref(inside)) and inside.value\n"
        "k.QueryInformationJobObject.argtypes=(W.HANDLE,C.c_int,C.c_void_p,W.DWORD,C.c_void_p)\n"
        "limits=job.ExtendedLimits()\n"
        "assert k.QueryInformationJobObject(None,9,C.byref(limits),C.sizeof(limits),None)\n"
        "print(json.dumps([limits.ProcessMemoryLimit,limits.JobMemoryLimit,"
        "bool(limits.Basic.LimitFlags & job.KILL_ON_CLOSE)]),flush=True)\n"
        "if len(sys.argv)==2: subprocess.run([sys.executable,'-I','-S',__file__,sys.argv[1],'child'],check=True)\n",
        encoding="ascii")
    for size in (None, 256):
        status, raw = launch.supervised(
            [sys.executable, "-I", "-S", str(check), str(launcher.with_name("windows_job.py"))],
            os.environ, 12, memory_mib=size)
        expected = [(size or 512) * 1024**2] * 2 + [True]
        assert status == 0 and list(map(json.loads, raw.splitlines())) == [expected, expected]

    real_api = job.kernel_api()
    original = real_api.IsProcessInJob
    try:
        # Inject an enrollment-verification failure before the primary thread is resumed.
        real_api.IsProcessInJob = lambda *_: True  # The output BOOL remains false.
        with patch.object(job, "kernel_api", return_value=real_api):
            try:
                job.run([sys.executable, "-I", "-S", "-c",
                         "import pathlib,sys;pathlib.Path(sys.argv[1]).touch()", str(marker)],
                        os.environ, 5, 1024, 128)
            except job.JobError as exc:
                assert "not assigned" in str(exc)
            else:
                raise AssertionError("accepted unverified job membership")
        assert not marker.exists()
    finally:
        real_api.IsProcessInJob = original

    noisy = [sys.executable, "-I", "-S", "-c", "import sys; sys.stdout.write('p'*8192)"]
    try:
        launch.supervised(noisy, os.environ, 5, 1024)
    except launch.ObservationError as exc:
        assert "output limit" in str(exc) and "p" * 64 not in str(exc)
    else:
        raise AssertionError("oversize job output was accepted")
    verify_windows_lifecycle(launcher, root, real_api)


def verify_windows_lifecycle(launcher, root, k):
    from ctypes import wintypes as W

    k.OpenProcess.argtypes = (W.DWORD, W.BOOL, W.DWORD)
    k.OpenProcess.restype = W.HANDLE
    sentinel = root / "child.py"
    sentinel.write_text(
        "import json,os,pathlib,subprocess,sys,time\n"
        "child=subprocess.Popen([sys.executable,'-I','-S','-c','import time;time.sleep(25)'],"
        "stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)\n"
        "ready=pathlib.Path(sys.argv[1]); tmp=ready.with_suffix('.tmp')\n"
        "tmp.write_text(json.dumps([os.getpid(),child.pid])); tmp.replace(ready)\n"
        "while not pathlib.Path(sys.argv[2]).exists(): time.sleep(0.01)\n", encoding="ascii")
    driver = root / "driver.py"
    driver.write_text(
        "import importlib.util,os,sys\n"
        "s=importlib.util.spec_from_file_location('launch', sys.argv[1]); "
        "m=importlib.util.module_from_spec(s);s.loader.exec_module(m)\n"
        "try: rc,_=m.supervised([sys.executable,'-I','-S',*sys.argv[2:5]],os.environ,int(sys.argv[5]))\n"
        "except m.ObservationError as e: print(str(e));sys.exit(2)\n"
        "sys.exit(rc)\n", encoding="ascii")
    for mode in ("completion", "timeout", "cancel"):
        ready, finish = root / (mode + ".ready"), root / (mode + ".finish")
        cmd = [sys.executable, "-I", "-S", str(driver), str(launcher), str(sentinel),
               str(ready), str(finish), "5" if mode == "timeout" else "15"]
        with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as supervisor:
            handles = []
            try:
                until = time.monotonic() + 10
                while not ready.exists() and supervisor.poll() is None and time.monotonic() < until:
                    time.sleep(0.01)
                assert ready.exists(), "job did not start its sentinel"
                for pid in json.loads(ready.read_text()):
                    handle = k.OpenProcess(0x100000, False, pid)  # SYNCHRONIZE
                    assert handle and k.WaitForSingleObject(handle, 0) == 258
                    handles.append(handle)
                if mode == "completion":
                    finish.touch()
                elif mode == "cancel":
                    supervisor.kill()
                out, err = supervisor.communicate(timeout=12)
                if mode == "timeout":
                    assert supervisor.returncode == 2 and b"time limit" in out and not err
                elif mode == "completion":
                    assert supervisor.returncode == 0 and not out and not err
                assert all(k.WaitForSingleObject(h, 4000) == 0 for h in handles), mode
            finally:
                if supervisor.poll() is None:
                    supervisor.kill()
                    supervisor.wait()
                for handle in handles:
                    k.CloseHandle(handle)


def verify(launcher, lua):
    command = [sys.executable, "-I", "-S", str(launcher), "--lua", str(lua)]
    with tempfile.TemporaryDirectory(prefix="require-lens-limits-") as tmp:
        root = Path(tmp)
        startup = root / "startup.lua"
        marker = root / "ran"

        def run(options, prefix=None):
            return subprocess.run((prefix or []) + command + options, cwd=root, capture_output=True,
                                  timeout=15, check=False)

        startup.write_text('assert(io.open("ran","w")):close()\n', encoding="ascii")
        if os.name == "nt":
            verify_windows(launcher, lua, root, startup, marker, run)
            return

        if not sys.platform.startswith("linux"):
            result = run(["--snapshot", "--startup", str(startup), "--memory-mib", "128"])
            assert result.returncode == 2 and not result.stdout and not marker.exists()
            success = run(["--doctor", "--format", "json"])
            assert success.returncode == 0 and json.loads(success.stdout)["outcome"] == "available"
            return

        import resource
        inherited = [n for n in resource.getrlimit(resource.RLIMIT_AS) if n != resource.RLIM_INFINITY]
        for args, requested, parent_limit in (([], 512, None), (["--memory-mib", "128"], 128, None),
                                              (["--memory-mib", "256"], 256, 96)):
            effective = min([requested * 1024**2] + inherited +
                            ([parent_limit * 1024**2] if parent_limit else []))
            startup.write_text(
                'local f=assert(io.open("/proc/self/limits")); local line=f:read("*a"); f:close()\n'
                'local soft,hard=line:match("Max address space%s+(%d+)%s+(%d+)");\n'
                f'assert(tonumber(soft)=={effective} and tonumber(hard)=={effective}); '
                'assert(io.open("ran","w")):close()\n', encoding="ascii")
            prefix = None
            if parent_limit:
                # Keep the hard limit larger to verify that the inherited soft limit wins.
                prepare = ("import os,resource,sys; resource.setrlimit(resource.RLIMIT_AS, "
                           f"({effective}, {min([160*1024**2] + inherited)})); os.execv(sys.argv[1],sys.argv[1:])")
                prefix = [sys.executable, "-I", "-S", "-c", prepare]
            result = run(["--snapshot", "--startup", str(startup), *args], prefix)
            assert result.returncode == 0 and marker.is_file(), result.stderr
            assert json.loads(result.stdout)["schema_version"] == 2
            marker.unlink()
        for size in ("0", "63", "2049"):
            result = run(["--snapshot", "--memory-mib", size, "--startup", str(startup)])
            assert result.returncode == 2 and not result.stdout and not marker.exists()
        result = run(["--modules", "math", "--format", "json", "--memory-mib", "128"])
        assert result.returncode == 0 and json.loads(result.stdout)["operation"] == "inspect-modules"
        assert run(["--memory-mib", "128", "math"]).returncode == 2

        module = load_file("tested_launcher", launcher)
        # Reserve address space only. No pages are written even if the limit is wrong.
        reserve = ("import errno,mmap,sys\ntry: m=mmap.mmap(-1,256*1024**2)\n"
                   "except OSError as e: sys.exit(0 if e.errno == errno.ENOMEM else 1)\n"
                   "else: m.close(); sys.exit(1)")
        rc, output = module.supervised([sys.executable, "-I", "-S", "-c", reserve],
                                       os.environ, 5, memory_mib=64)
        assert rc == 0 and not output, "the kernel allowed a reservation beyond the limit"


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--lua", type=Path, required=True)
    parser.add_argument("--launcher", type=Path,
                        default=Path(__file__).resolve().parents[1] / "bin/require-lens.py")
    args = parser.parse_args()
    verify(args.launcher.resolve(), args.lua.resolve())
    print("Supervisor platform and resource contract: PASS")
