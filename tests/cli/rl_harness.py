"""Shared helpers for the Require Lens acceptance suite (stdlib only)."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
LUA_VARIANTS = {
    "5.1.5": "lua-5.1.5-posix",
    "5.2.4": "lua-5.2.4-posix",
    "5.3.6": "lua-5.3.6",
    "5.4.8": "lua-5.4.8",
    "5.4.8-int32": "lua-5.4.8-int32",
    "5.5.1": "lua-5.5.1",
    "luajit-2.1": "luajit-2.1",
}
LUA_VERSIONS = tuple(LUA_VARIANTS)


def is_lua51_style(version: str) -> bool:
    return version.startswith("5.1") or version == "luajit-2.1"


def lua_bin(version: str) -> Path:
    return REPO / ".deps" / LUA_VARIANTS[version] / "bin" / "lua"


def launcher() -> Path:
    override = os.environ.get("REQUIRE_LENS_LAUNCHER")
    return Path(override) if override else REPO / "bin" / "require-lens"


def bundle() -> Path:
    override = os.environ.get("REQUIRE_LENS_BUNDLE")
    return Path(override) if override else REPO / "build" / "require-lens.lua"


def base_env() -> dict[str, str]:
    return {"LC_ALL": "C", "PATH": "/usr/bin:/bin"}


@dataclass
class Result:
    case: str
    version: str
    status: str
    reason: str = ""
    duration: float = 0.0
    subcases: list[dict] = field(default_factory=list)

    def to_json(self) -> dict:
        return {
            "id": self.case,
            "version": self.version,
            "status": self.status,
            "reason": self.reason,
            "duration": round(self.duration, 4),
            "subcases": self.subcases,
        }


class SkipCase(Exception):
    pass


def run(cmd: list[str], *, env: dict[str, str], cwd: Path, timeout: float = 15) -> subprocess.CompletedProcess:
    return subprocess.run(
        [str(part) for part in cmd],
        cwd=str(cwd),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        check=False,
    )


def lens(
    version: str,
    module: str,
    *,
    lua_path: str | None = None,
    cpath: str | None = None,
    env_extra: dict[str, str] | None = None,
    cwd: Path,
    fmt: str = "json",
    timeout: float = 15,
    launcher_path: Path | None = None,
    lua_path_override: str | None = None,
    extra_args: list[str] | tuple[str, ...] = (),
) -> subprocess.CompletedProcess:
    env = base_env()
    if lua_path is not None:
        env["LUA_PATH"] = lua_path
    if cpath is not None:
        env["LUA_CPATH"] = cpath
    if env_extra:
        env.update(env_extra)
    binary = lua_path_override or str(lua_bin(version))
    cmd = [launcher_path or launcher(), "--lua", binary, "--format", fmt,
           *extra_args, module]
    return run(cmd, env=env, cwd=cwd, timeout=timeout)


def oracle(version: str, code: str, *, env_extra: dict[str, str] | None = None,
           cwd: Path, timeout: float = 15) -> subprocess.CompletedProcess:
    env = base_env()
    if env_extra:
        env.update(env_extra)
    return run([lua_bin(version), "-e", code], env=env, cwd=cwd, timeout=timeout)


def direct_bundle(version: str, code: str, *args: str, cwd: Path,
                  env_extra: dict[str, str] | None = None,
                  timeout: float = 15) -> subprocess.CompletedProcess:
    """Run the bundle through a trusted -e harness (used for preload state)."""
    env = base_env()
    if env_extra:
        env.update(env_extra)
    cmd = [lua_bin(version), "-e", code, bundle(), *args]
    return run(cmd, env=env, cwd=cwd, timeout=timeout)


def parse_json_report(proc: subprocess.CompletedProcess) -> dict:
    assert proc.stdout, f"stdout is empty (exit {proc.returncode}, stderr={proc.stderr!r})"
    text = proc.stdout.decode("utf-8")
    return json.loads(text)


def findings(report: dict) -> dict[str, dict]:
    result: dict[str, dict] = {}
    for finding in report["findings"]:
        result.setdefault(finding["code"], finding)
    return result


def finding_codes(report: dict) -> list[str]:
    return [finding["code"] for finding in report["findings"]]


def candidate_paths(report: dict, stage: str | None = None) -> list[str]:
    return [c["path"] for c in report["candidates"] if stage is None or c["stage"] == stage]


def states_by_path(report: dict) -> dict[str, str]:
    return {c["path"]: c["state"] for c in report["candidates"]}


def searchpath_error(version: str, name: str, path: str, *, env_extra: dict[str, str] | None = None,
                     cwd: Path) -> list[str]:
    if version.startswith("5.1"):
        code = (
            "package.path=" + json.dumps(path) + "; package.cpath=''; "
            "local result=package.loaders[2](" + json.dumps(name) + "); "
            "if type(result)=='string' then io.write(result) else io.write('FOUND\\n') end"
        )
    else:
        code = (
            "local p,e=package.searchpath(" + json.dumps(name) + "," + json.dumps(path) + ");"
            " if p then io.write('FOUND\\n'..p) else io.write(tostring(e)) end"
        )
    proc = oracle(version, code, env_extra=env_extra, cwd=cwd)
    assert proc.returncode == 0, proc.stderr.decode("utf-8", "replace")
    import re
    trace = []
    for line in proc.stdout.decode().splitlines():
        match = re.search(r"no file '(.*)'$", line)
        if match:
            trace.append(match.group(1))
    return trace


def write(path: Path, data: str | bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(data, bytes):
        path.write_bytes(data)
    else:
        path.write_text(data, encoding="utf-8")


def build_c_module(version: str, source: Path, output: Path, *, include_version: str | None = None,
                   cflags: list[str] | None = None, ldflags: list[str] | None = None) -> None:
    include_variant = include_version or version
    include = REPO / ".deps" / LUA_VARIANTS[include_variant] / "include"
    if include_variant == "luajit-2.1":
        include /= "luajit-2.1"
    output.parent.mkdir(parents=True, exist_ok=True)
    cmd = ["gcc", "-shared", "-fPIC", "-O2", "-I", str(include)]
    if cflags:
        cmd.extend(cflags)
    cmd.extend([str(source), "-o", str(output)])
    if ldflags:
        cmd.extend(ldflags)
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert proc.returncode == 0, proc.stderr.decode("utf-8", "replace")


def effective_searchpath_error(version: str, name: str, *, env_extra: dict[str, str],
                              cwd: Path) -> list[str]:
    """Trace package.searchpath using the interpreter's effective package.path."""
    import re
    if version.startswith("5.1"):
        code = (
            "package.cpath=''; local result=package.loaders[2](" + json.dumps(name) + "); "
            "if type(result)=='string' then io.write(result) else io.write('FOUND\\n') end"
        )
    else:
        code = (
            "local p,e=package.searchpath(" + json.dumps(name) + ",package.path);"
            " if p then io.write('FOUND\\n'..p) else io.write(tostring(e)) end"
        )
    proc = oracle(version, code, env_extra=env_extra, cwd=cwd)
    assert proc.returncode == 0, proc.stderr.decode("utf-8", "replace")
    trace = []
    for line in proc.stdout.decode().splitlines():
        match = re.search(r"no file '(.*)'$", line)
        if match:
            trace.append(match.group(1))
    return trace
