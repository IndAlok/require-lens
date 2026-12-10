import json
import subprocess
import tarfile
from pathlib import Path
from rl_harness import REPO, lua_bin


def make(target: str, *, cwd: Path, env_extra: dict[str, str] | None = None,
         prefix: Path | None = None) -> subprocess.CompletedProcess:
    env = {"LC_ALL": "C", "PATH": "/usr/bin:/bin", "HOME": str(cwd)}
    if env_extra:
        env.update(env_extra)
    cmd = ["make", target]
    if prefix is not None:
        cmd.append(f"PREFIX={prefix}")
    return subprocess.run(cmd, cwd=str(cwd), env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)


def run_installed(prefix: Path, cwd: Path, version: str) -> subprocess.CompletedProcess:
    env = {"LC_ALL": "C", "PATH": str(prefix / "bin") + ":/usr/bin:/bin",
           "LUA_PATH": "", "LUA_CPATH": ""}
    return subprocess.run(
        [str(prefix / "bin/require-lens"), "--lua", str(lua_bin(version)),
         "--format", "json", "math"],
        cwd=str(cwd), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    prefix = tmp / "prefix with space"
    foreign = prefix / "share/doc/require-lens/docs/keep.txt"
    foreign.parent.mkdir(parents=True)
    foreign.write_text("existing file\n")
    conflict = tmp / "conflict"
    (conflict / "bin").mkdir(parents=True)
    original = conflict / "bin/require-lens"
    original.write_text("external\n")
    proc = make("install", cwd=REPO, prefix=conflict)
    assert proc.returncode != 0 and b"unowned file" in proc.stderr
    assert original.read_text() == "external\n" and not (conflict / "share").exists()

    alias = tmp / "alias"
    alias.mkdir()
    (alias / "bin").symlink_to(conflict / "bin", target_is_directory=True)
    proc = make("install", cwd=REPO, prefix=alias)
    assert proc.returncode != 0 and b"symbolic link" in proc.stderr
    assert original.read_text() == "external\n"

    proc = make("install", cwd=REPO, prefix=prefix)
    assert proc.returncode == 0, proc.stderr.decode()
    assert (prefix / "bin/require-lens").is_file()
    installed_python = prefix / "bin/require-lens.py"
    assert installed_python.is_file()
    assert installed_python.read_bytes() == (REPO / "bin/require-lens.py").read_bytes()
    version_result = subprocess.run(
        ["python3", str(installed_python), "--version"], cwd=str(tmp),
        env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert version_result.returncode == 0
    assert version_result.stdout.strip() == b"require-lens " + (
        (REPO / "VERSION").read_bytes().strip())
    assert (prefix / "share/require-lens/require-lens.lua").is_file()
    assert (prefix / "share/require-lens/diagnostics.lua").is_file()
    assert (prefix / "share/require-lens/compile-probe.lua").is_file()
    assert (prefix / "share/require-lens/source-deps.lua").is_file()
    installed_adapter = (prefix / "share/doc/require-lens/examples/adapters/"
                         "fennel_cache.lua")
    assert installed_adapter.is_file()
    installed_luarocks_adapter = (
        prefix / "share/doc/require-lens/examples/adapters/luarocks_loader.lua")
    assert installed_luarocks_adapter.is_file()
    assert (installed_luarocks_adapter.read_bytes()
            == (REPO / "examples/adapters/luarocks_loader.lua").read_bytes())
    installed_neovim_adapter = (
        prefix / "share/doc/require-lens/examples/adapters/neovim.lua")
    assert installed_neovim_adapter.is_file()
    assert (installed_neovim_adapter.read_bytes()
            == (REPO / "examples/adapters/neovim.lua").read_bytes())
    installed_openresty_adapter = (
        prefix / "share/doc/require-lens/examples/adapters/openresty.lua")
    assert installed_openresty_adapter.is_file()
    assert (installed_openresty_adapter.read_bytes()
            == (REPO / "examples/adapters/openresty.lua").read_bytes())
    installed_schema = (prefix / "share/doc/require-lens/docs/schemas/"
                        "require-lens-report-v1.schema.json")
    installed_schema_v2 = (prefix / "share/doc/require-lens/docs/schemas/"
                           "require-lens-report-v2.schema.json")
    installed_schema_v3 = (prefix / "share/doc/require-lens/docs/schemas/"
                           "require-lens-report-v3.schema.json")
    installed_schema_v4 = (prefix / "share/doc/require-lens/docs/schemas/"
                           "require-lens-report-v4.schema.json")
    installed_snapshot_schema = (prefix / "share/doc/require-lens/docs/schemas/"
                                 "require-lens-snapshot-v1.schema.json")
    installed_snapshot_schema_v2 = (prefix / "share/doc/require-lens/docs/schemas/"
                                    "require-lens-snapshot-v2.schema.json")
    installed_comparison_schema = (prefix / "share/doc/require-lens/docs/schemas/"
                                   "require-lens-snapshot-comparison-v1.schema.json")
    assert installed_schema.is_file()
    assert installed_schema_v2.is_file()
    assert installed_schema_v3.is_file()
    assert installed_schema_v4.is_file()
    assert installed_snapshot_schema.is_file()
    assert installed_snapshot_schema_v2.is_file()
    assert installed_comparison_schema.is_file()
    assert ((prefix / "share/require-lens/diagnostics.lua").read_bytes()
            == (REPO / "src/diagnostics.lua").read_bytes())
    assert (prefix / "share/require-lens/install-manifest.txt").is_file()

    outside = tmp / "outside cwd"
    outside.mkdir()
    proc = run_installed(prefix, outside, version)
    assert proc.returncode == 0, proc.stderr.decode()
    report = json.loads(proc.stdout.decode())
    assert report["outcome"] == "located"
    assert report["selected"] == {"stage": "loaded"}

    script = prefix / "bin/require-lens"
    original_script = script.read_bytes()
    script.write_bytes(original_script + b"\n# local edit\n")
    proc = make("uninstall", cwd=REPO, prefix=prefix)
    assert proc.returncode != 0 and b"modified" in proc.stderr
    assert (prefix / "share/require-lens/require-lens.lua").is_file()
    script.write_bytes(original_script)
    assert make("install", cwd=REPO, prefix=prefix).returncode == 0

    decoy = prefix / "keep-me.txt"
    decoy.write_text("keep\n")
    proc = make("uninstall", cwd=REPO, prefix=prefix)
    assert proc.returncode == 0, proc.stderr.decode()
    assert decoy.exists() and foreign.read_text() == "existing file\n"
    assert not (prefix / "bin/require-lens").exists()
    assert not installed_python.exists()
    assert not (prefix / "share/require-lens/require-lens.lua").exists()
    assert not (prefix / "share/require-lens/diagnostics.lua").exists()
    assert not (prefix / "share/require-lens/compile-probe.lua").exists()
    assert not (prefix / "share/require-lens/source-deps.lua").exists()
    assert not installed_adapter.exists()
    assert not installed_luarocks_adapter.exists()
    assert not installed_neovim_adapter.exists()
    assert not installed_openresty_adapter.exists()
    assert not installed_schema.exists()
    assert not installed_schema_v2.exists()
    assert not installed_schema_v3.exists()
    assert not installed_schema_v4.exists()
    assert not installed_comparison_schema.exists()
    subcases.append({"id": "R15.source", "status": "pass",
                     "detail": "source install, independence, uninstall"})

    dist = REPO / "dist"
    release_name = "require-lens-" + (REPO / "VERSION").read_text().strip()
    proc = make("dist", cwd=REPO)
    assert proc.returncode == 0, proc.stderr.decode()
    with tarfile.open(dist / f"{release_name}.tar.gz") as archive:
        archive.extractall(tmp / "unpacked")
    release_dir = tmp / "unpacked" / release_name
    assert (release_dir / "bin/require-lens.py").is_file()
    tar_prefix = tmp / "tar prefix with space"
    proc = make("install", cwd=release_dir, prefix=tar_prefix)
    assert proc.returncode == 0, proc.stderr.decode()
    proc = run_installed(tar_prefix, outside, version)
    assert proc.returncode == 0, proc.stderr.decode()

    assert (release_dir / "examples/ci/check-module.sh").is_file()
    assert (release_dir / "examples/adapters/fennel_cache.lua").is_file()
    assert (release_dir / "examples/adapters/luarocks_loader.lua").is_file()
    assert (release_dir / "examples/adapters/neovim.lua").is_file()
    assert (release_dir / "examples/adapters/openresty.lua").is_file()
    assert (release_dir / "examples/fennel/cache_searcher.lua").is_file()
    assert (release_dir / "docs/schemas/require-lens-report-v1.schema.json").is_file()
    assert (release_dir / "docs/schemas/require-lens-report-v2.schema.json").is_file()
    assert (release_dir / "docs/schemas/require-lens-report-v3.schema.json").is_file()
    assert (release_dir / "docs/schemas/require-lens-report-v4.schema.json").is_file()
    assert (release_dir / "docs/schemas/require-lens-snapshot-v1.schema.json").is_file()
    assert (release_dir / "docs/schemas/require-lens-snapshot-v2.schema.json").is_file()
    assert (release_dir / "docs/schemas/require-lens-snapshot-comparison-v1.schema.json").is_file()
    assert (release_dir / "share/require-lens/diagnostics.lua").is_file()
    assert (release_dir / "share/require-lens/compile-probe.lua").is_file()
    assert (release_dir / "share/require-lens/source-deps.lua").is_file()
    assert ((release_dir / "share/require-lens/diagnostics.lua").read_bytes()
            == (REPO / "src/diagnostics.lua").read_bytes())
    assert (tar_prefix / "share/doc/require-lens/examples/ci/check-module.sh").is_file()
    assert (tar_prefix / "share/doc/require-lens/examples/adapters/fennel_cache.lua").is_file()
    assert (tar_prefix / "share/doc/require-lens/examples/adapters/luarocks_loader.lua").is_file()
    assert (tar_prefix / "share/doc/require-lens/examples/adapters/neovim.lua").is_file()
    assert (tar_prefix / "share/doc/require-lens/examples/adapters/openresty.lua").is_file()
    subcases.append({"id": "R15.tarball", "status": "pass",
                     "detail": "tarball install and CI example"})
