from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys

from rl_harness import REPO, base_env, launcher, lua_bin, run as run_process


def compare_command(version: str, left: Path, right: Path, *options: str) -> list[str]:
    return [str(launcher()), "--lua", str(lua_bin(version)),
            "--compare-snapshots", str(left), str(right), *options]


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    diagnostics = REPO / "src/diagnostics.lua"
    for command in (
        [str(launcher()), "--help"],
        [sys.executable, str(REPO / "bin/require-lens.py"), "--help"],
    ):
        help_result = subprocess.run(command, env=base_env(), cwd=str(tmp),
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     timeout=10, check=False)
        assert help_result.returncode == 0 and b"--compare-snapshots" in help_result.stdout
    subcases.append({"id": "R24.help", "status": "pass",
                     "detail": "both launchers document snapshot comparison"})

    make_snapshot = tmp / "make-snapshot.lua"
    make_snapshot.write_text(
        "local diagnostics = dofile(arg[1])\n"
        "io.write(assert(diagnostics.snapshot_json()))\n",
        encoding="utf-8")
    created = subprocess.run(
        [str(lua_bin(version)), "--", str(make_snapshot), str(diagnostics)],
        cwd=str(tmp), env=base_env(), stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, timeout=10, check=False)
    assert created.returncode == 0, created.stderr.decode("utf-8", "replace")
    json.loads(created.stdout.decode("utf-8"))

    left = tmp / "left snapshot λ.json"
    right = tmp / "right snapshot λ.json"
    left.write_bytes(created.stdout)
    changed = json.loads(created.stdout.decode("utf-8"))
    changed["package"]["path"] += ";private/?.lua"
    changed["runtime"]["implementation"] = "/private/home/runtime"
    changed["package"]["loaded"].append({
        "name": "private.secret_module", "value_type": "table", "truthy": True,
    })
    changed["package"]["loaded"].append({
        "name": "private.slash_module/with~reserved/path",
        "value_type": "table", "truthy": True,
    })
    changed["package"]["preload"].append({
        "name": "private.preload_module/with~reserved/path",
        "value_type": "function", "truthy": True,
    })
    right.write_text(json.dumps(changed, ensure_ascii=False), encoding="utf-8")

    marker = tmp / "startup-hook-ran"
    env = base_env()
    env["LUA_INIT"] = 'local f=assert(io.open("%s","w")); f:close()' % marker
    normal = run_process(
        compare_command(version, left, right, "--format", "json"),
        env=env, cwd=tmp, timeout=15)
    assert normal.returncode == 1, normal.stderr.decode("utf-8", "replace")
    report = json.loads(normal.stdout.decode("utf-8"))
    assert report["operation"] == "compare-snapshots"
    assert report["outcome"] == "different" and report["truncated"] is False
    assert not report["values_included"]
    paths = [item["path"] for item in report["changes"]]
    assert "/package/path" in paths
    assert "/package/loaded/private.secret_module" in paths
    assert all("before" not in item and "after" not in item for item in report["changes"])
    assert "private/?.lua" not in normal.stdout.decode("utf-8")
    assert not marker.exists(), "snapshot comparison executed LUA_INIT"
    subcases.append({"id": "R24.compare", "status": "pass",
                     "detail": "CLI reports bounded differences without exposing snapshot values"})

    redacted = run_process(
        compare_command(version, left, right, "--format", "json", "--redact"),
        env=base_env(), cwd=tmp, timeout=15)
    assert redacted.returncode == 1
    redacted_json = redacted.stdout.decode("utf-8")
    redacted_report = json.loads(redacted_json)
    assert redacted_report["redacted"] is True
    assert "private.secret_module" not in redacted_json
    assert "private.slash_module" not in redacted_json
    assert "private.preload_module" not in redacted_json
    assert "<module-1>" in redacted_json
    assert "/private/home/runtime" not in redacted_json
    text_result = run_process(
        compare_command(version, left, right, "--redact"),
        env=base_env(), cwd=tmp, timeout=15)
    assert text_result.returncode == 1
    assert b"Snapshot comparison: different" in text_result.stdout
    assert b"private.secret_module" not in text_result.stdout
    subcases.append({"id": "R24.redact", "status": "pass",
                     "detail": "text and JSON output redact private module names"})

    same = run_process(compare_command(version, left, left, "--format", "json"),
                   env=base_env(), cwd=tmp, timeout=15)
    assert same.returncode == 0
    assert json.loads(same.stdout)["outcome"] == "identical"
    subcases.append({"id": "R24.identical", "status": "pass",
                     "detail": "identical snapshots return the success status"})

    incomplete_state = json.loads(created.stdout.decode("utf-8"))
    incomplete_state["limits"]["truncated"] = True
    incomplete = tmp / "incomplete.json"
    incomplete.write_text(json.dumps(incomplete_state), encoding="utf-8")
    bounded = run_process(
        compare_command(version, left, incomplete, "--format", "json"),
        env=base_env(), cwd=tmp, timeout=15)
    assert bounded.returncode == 3
    assert json.loads(bounded.stdout)["outcome"] == "incomplete"
    subcases.append({"id": "R24.incomplete", "status": "pass",
                     "detail": "truncated source snapshots preserve the uncertain exit status"})

    invalid = tmp / "invalid.json"
    invalid.write_text('{"credential":"do-not-print",', encoding="utf-8")
    rejected = run_process(compare_command(version, left, invalid),
                       env=base_env(), cwd=tmp, timeout=15)
    assert rejected.returncode == 2 and rejected.stdout == b""
    assert b"do-not-print" not in rejected.stderr
    subcases.append({"id": "R24.invalid", "status": "pass",
                     "detail": "malformed snapshots fail without echoing their contents"})

    fifo = tmp / "snapshot.fifo"
    if hasattr(os, "mkfifo"):
        os.mkfifo(fifo)
        rejected = run_process(compare_command(version, fifo, right),
                           env=base_env(), cwd=tmp, timeout=5)
        assert rejected.returncode == 2 and b"cannot read snapshot" in rejected.stderr
        subcases.append({"id": "R24.special", "status": "pass",
                         "detail": "special-file input is rejected without blocking"})

    direct_python = subprocess.run(
        [sys.executable, str(REPO / "bin/require-lens.py"), "--lua",
         str(lua_bin(version)), "--compare-snapshots", str(left), str(right),
         "--format", "json"], cwd=str(tmp), env=base_env(),
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15, check=False)
    assert direct_python.returncode == 1
    assert json.loads(direct_python.stdout)["outcome"] == "different"
    subcases.append({"id": "R24.launchers", "status": "pass",
                     "detail": "shell and portable Python launchers expose the same operation"})

    fake_interpreter = tmp / "fake interpreter"
    fake_interpreter.write_text("#!/bin/sh\nprintf '[]\\n'\n", encoding="utf-8")
    fake_interpreter.chmod(0o755)
    malformed_helper = run_process(
        [str(launcher()), "--lua", str(fake_interpreter), "--compare-snapshots",
         str(left), str(right)], env=base_env(), cwd=tmp, timeout=15)
    assert malformed_helper.returncode == 2 and malformed_helper.stdout == b""
    assert b"invalid response" in malformed_helper.stderr
    subcases.append({"id": "R24.protocol", "status": "pass",
                     "detail": "invalid helper output fails before report rendering"})

    inaccessible_interpreter = tmp / "inaccessible interpreter"
    inaccessible_interpreter.write_text("not executable\n", encoding="utf-8")
    inaccessible = run_process(
        [str(launcher()), "--lua", str(inaccessible_interpreter),
         "--compare-snapshots", str(left), str(right), "--redact"],
        env=base_env(), cwd=tmp, timeout=15)
    assert inaccessible.returncode == 2 and inaccessible.stdout == b""
    assert str(inaccessible_interpreter).encode() not in inaccessible.stderr
    subcases.append({"id": "R24.error-redaction", "status": "pass",
                     "detail": "process errors do not echo private interpreter paths"})

    python_startup = tmp / "python-startup"
    python_startup.mkdir()
    python_marker = tmp / "PYTHON-SITECUSTOMIZE-RAN"
    (python_startup / "sitecustomize.py").write_text(
        "open(%r, 'w').close()\n" % str(python_marker), encoding="utf-8")
    isolated_env = base_env()
    isolated_env["PYTHONPATH"] = str(python_startup)
    isolated = run_process(
        compare_command(version, left, right, "--format", "json"),
        env=isolated_env, cwd=tmp, timeout=15)
    assert isolated.returncode == 1
    assert not python_marker.exists(), "shell launcher executed Python sitecustomize"
    subcases.append({"id": "R24.python-startup", "status": "pass",
                     "detail": "shell launcher isolates the Python helper from site hooks"})
