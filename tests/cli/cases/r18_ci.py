import json
import os
import subprocess
from pathlib import Path
from rl_harness import REPO, build_c_module, lua_bin, write

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"
SCRIPT = REPO / "examples" / "ci" / "check-module.sh"


def run_ci(env_extra, cwd):
    env = {"LC_ALL": "C", "PATH": "/usr/bin:/bin", "HOME": str(cwd)}
    env.update(env_extra)
    return subprocess.run([str(SCRIPT)], cwd=str(cwd), env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    staged = tmp / "staged"
    build_c_module(version, FIXTURES / "demo_core.c", staged / "demo" / "core.so")
    (tmp / "empty").mkdir()
    artifact = tmp / "artifacts"
    base = {
        "LUA_BIN": str(lua_bin(version)),
        "STAGED_TREE": str(staged),
        "MODULES": "demo.core",
        "ARTIFACT_DIR": str(artifact),
        "REQUIRE_LENS": str(REPO / "bin/require-lens"),
        "LUA_PATH": str(tmp / "empty/?.lua"),
    }
    proc = run_ci(base, tmp)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    report = json.loads((artifact / "demo.core.json").read_text())
    assert report["outcome"] == "located"
    subcases.append({"id": "R18.pass", "status": "pass", "detail": "0 passes CI"})

    broken_tree = tmp / "broken"
    broken_tree.mkdir()
    (broken_tree / "broken.so").write_text("not an ELF\n")
    broken_env = dict(base, STAGED_TREE=str(broken_tree), MODULES="broken",
                      ARTIFACT_DIR=str(tmp / "broken-artifacts"))
    proc = run_ci(broken_env, tmp)
    assert proc.returncode != 0
    assert b"PROVEN FAILURE" in proc.stdout
    subcases.append({"id": "R18.blocked", "status": "pass", "detail": "1 fails CI"})

    missing_tools = tmp / "no-tools"
    missing_tools.mkdir()
    config_env = dict(base, REQUIRE_LENS_TOOL_PATH=str(missing_tools),
                      ARTIFACT_DIR=str(tmp / "config-artifacts"))
    proc = run_ci(config_env, tmp)
    assert proc.returncode != 0
    assert b"DIAGNOSTIC ERROR" in proc.stdout
    subcases.append({"id": "R18.error", "status": "pass", "detail": "2 fails CI"})

    review_tree = tmp / "review"
    build_c_module(version, FIXTURES / "other_entry.c", review_tree / "demo.so")
    review_env = dict(base, STAGED_TREE=str(review_tree), MODULES="demo",
                      ARTIFACT_DIR=str(tmp / "review-artifacts"))
    proc = run_ci(review_env, tmp)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    assert b"NEEDS REVIEW" in proc.stdout
    failing = dict(review_env, FAIL_ON_UNCERTAIN="1")
    proc = run_ci(failing, tmp)
    assert proc.returncode != 0
    assert b"UNCERTAIN" in proc.stdout
    subcases.append({"id": "R18.uncertain", "status": "pass",
                     "detail": "3 review or fail by policy"})
