"""Exercise LuaRocks' real two-tree loader in a disposable Lua 5.4 process."""
from __future__ import annotations

import argparse
import json
import os
import re
import signal
import subprocess
import tempfile
import zipfile
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]
MODULE = "rl_conflict"


def lua_string(value: Path) -> str:
    text = str(value)
    if "\n" in text or "\r" in text:
        raise ValueError("test paths cannot contain line breaks")
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def run(command: list[str], *, cwd: Path, env: dict[str, str], timeout: int = 30) -> str:
    process = subprocess.Popen(
        command,
        cwd=str(cwd),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=(os.name == "posix"),
    )
    try:
        output, _ = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        if os.name == "posix":
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        else:
            process.terminate()
        try:
            process.communicate(timeout=2)
        except subprocess.TimeoutExpired:
            if os.name == "posix":
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            else:
                process.kill()
            process.communicate()
        raise AssertionError("command timed out: " + " ".join(command))
    text = output.decode("utf-8", "replace")
    if process.returncode != 0:
        raise AssertionError(
            "command failed (%d): %s\n%s" %
            (process.returncode, " ".join(command), text[-8000:])
        )
    if len(output) > 1024 * 1024:
        raise AssertionError("command output exceeded 1 MiB")
    return text


def write_rock(source: Path, version: str, value: str) -> Path:
    source.mkdir(parents=True)
    (source / (MODULE + ".lua")).write_text(
        'return "%s"\n' % value, encoding="utf-8")
    rockspec = source / ("lens-fixture-" + version + ".rockspec")
    rockspec.write_text(
        "package = \"lens-fixture\"\n"
        "version = \"%s\"\n" % version +
        "source = { url = \"https://example.invalid/not-downloaded.tar.gz\" }\n"
        "description = { summary = \"controlled loader fixture\", license = \"MIT\" }\n"
        "build = { type = \"builtin\", modules = { [\"%s\"] = \"%s.lua\" } }\n"
        % (MODULE, MODULE),
        encoding="utf-8",
    )
    return rockspec


def write_config(path: Path, trees: list[Path]) -> None:
    path.write_text(
        "rocks_trees = {\n"
        + "\n".join(
            "  { name = %s, root = %s }," %
            (lua_string(Path("tree-%d" % index)), lua_string(tree))
            for index, tree in enumerate(trees, 1)
        )
        + "\n}\nrocks_servers = {}\n",
        encoding="utf-8",
    )


def run_case(
    lua: Path,
    repo: Path,
    share: Path,
    run_script: Path,
    root: Path,
    trees: list[Path],
    expected_tree: Path,
    expected_value: str,
    mode: str,
) -> list[str]:
    expected_path = (expected_tree / "share/lua/5.4" / (MODULE + ".lua")).resolve()
    candidate_path = (trees[1] / "share/lua/5.4" / (MODULE + ".lua")).resolve()
    if not expected_path.is_file() or not candidate_path.is_file():
        raise AssertionError("LuaRocks did not install both local fixture modules")
    env = {
        "HOME": str(root / "home"),
        "LC_ALL": "C",
        "LUA_CPATH": "",
        "LUA_PATH": str(share / "?.lua"),
        "LUAROCKS_CONFIG": str(root / ("config-" + mode + ".lua")),
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
    }
    output = run(
        [str(lua), str(run_script), str(repo), str(expected_path),
         str(candidate_path), expected_value],
        cwd=root,
        env=env,
        timeout=15,
    )
    expected = (
        "package.path=%s\n" % expected_value
        + "manifest=lens-fixture 2.0-1\n"
        + "require=%s; traced LuaRocks delegation\n" % expected_value
    )
    if output != expected:
        raise AssertionError("unexpected fixture output:\n" + output)
    launcher = Path(os.environ.get("REQUIRE_LENS_TEST_LAUNCHER") or repo / "bin/require-lens")
    if not launcher.is_absolute():
        raise AssertionError("REQUIRE_LENS_TEST_LAUNCHER must be an absolute path")
    bootstrap = root / ("startup-" + mode + ".lua")
    bootstrap.write_text(
        'require("luarocks.loader")\n'
        'package.preload.tree_check = function() '
        'assert(require("rl_conflict") == "%s"); return true end\n'
        'package.preload.tree_error = function() error("private loader failure") end\n' % expected_value,
        encoding="utf-8")
    command = [str(launcher), "--lua", str(lua), "--trace-load", "--format", "json",
               "--startup", str(bootstrap)]
    report = json.loads(run(command + ["tree_check"], cwd=root, env=env, timeout=12))
    if (report["outcome"] != "returned" or report["first_return_type"] != "boolean"
            or report["truncated"] or not any(event["kind"] == "loader-finish"
                and event.get("module") == MODULE for event in report["events"])):
        raise AssertionError("CLI did not observe the expected LuaRocks tree")
    private = json.loads(run(command + ["--redact", "tree_check"], cwd=root, env=env))
    if MODULE in json.dumps(private) or private["changed_slots"] != 0:
        raise AssertionError("CLI did not anonymize the load or restore the searcher")
    failed = subprocess.run(command + ["--redact", "tree_error"], cwd=root, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=12)
    if failed.returncode != 1 or failed.stderr or b"private loader failure" in failed.stdout:
        raise AssertionError("CLI did not preserve a private require error")
    failure = json.loads(failed.stdout)
    if failure["outcome"] != "raised" or failure["error_type"] != "string":
        raise AssertionError("CLI did not classify the require error")
    bootstrap.write_text('local loader = require("luarocks.loader"); '
                         'package.loaded["luarocks.loader"] = {luarocks_loader=loader.luarocks_loader}\n'
                         'package.preload.tree_check = function() '
                         'assert(io.open("unexpected-loader-call","w")):close() end\n',
                         encoding="utf-8")
    denied = subprocess.run(command + ["tree_check"], cwd=root, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=12)
    if (denied.returncode != 2 or denied.stdout or b"LuaRocks searcher identity" not in denied.stderr
            or (root / "unexpected-loader-call").exists()):
        raise AssertionError("CLI did not refuse a mismatched LuaRocks loader record")
    return output.rstrip("\n").splitlines() + ["supervised CLI: correct tree; identity check enforced"]


def check_project_rock(lua: Path, luarocks: Path, repo: Path, root: Path,
                       env: dict[str, str]) -> None:
    tree = root / "project tree"
    tool = [str(luarocks), "--no-project", "--lua-version=5.4", "--tree=" + str(tree)]
    version = (repo / "VERSION").read_text().strip() + "-1"
    spec = str(repo / f"require-lens-{version}.rockspec")
    binary = root / f"require-lens-{version}.all.rock"
    run([*tool, "lint", spec], cwd=root, env=env)
    run([*tool, "make", spec], cwd=repo, env=env)
    modules = tree / "share/lua/5.4"
    script = (
        'local rl = require("require_lens"); assert(rl.API_VERSION == 1); '
        'assert(rl.snapshot_json()); '
        'for _,name in ipairs({"fennel_cache","luarocks_loader","neovim","openresty"}) do '
        'assert(rl.register_adapter(require("require_lens.adapters." .. name))) end; '
        'assert(#rl.adapters() == 4)'
    )
    check_env = {**env, "LUA_PATH": str(modules / "?.lua"), "LUA_CPATH": ""}
    run([str(lua), "-e", script], cwd=root, env=check_env)
    run([*tool, "pack", "require-lens", version], cwd=root, env=env)
    with zipfile.ZipFile(binary) as packed:
        if packed.read("rock-doc/LICENSE") != (repo / "LICENSE").read_bytes():
            raise AssertionError("the packaged license differs from the project license")
        if {name for name in packed.namelist() if name.endswith((".md", "LICENSE"))} != {
                "rock-doc/LICENSE"}:
            raise AssertionError("unexpected documentation in the binary rock")
    run([*tool, "remove", "require-lens", version], cwd=root, env=env)
    if any(modules.rglob("*.lua")):
        raise AssertionError("LuaRocks left modules in the isolated tree")
    run([*tool, "install", str(binary)], cwd=root, env=env)
    run([str(lua), "-e", script], cwd=root, env=check_env)
    print("LuaRocks project rock: lint, make, load, pack, remove and reinstall: PASS")


def integration(lua: Path, luarocks: Path, share: Path, repo: Path) -> None:
    if os.name != "posix":
        raise ValueError("the LuaRocks fixture currently requires a POSIX environment")
    for path, label in ((lua, "Lua"), (luarocks, "LuaRocks"), (share, "LuaRocks Lua modules")):
        if not path.exists():
            raise ValueError("%s path does not exist: %s" % (label, path))
    version = run([str(luarocks), "--version"], cwd=repo,
                  env={"PATH": os.environ.get("PATH", "/usr/bin:/bin")}, timeout=10)
    if not re.search(r"\b3\.12\.2\b", version):
        raise AssertionError("fixture requires LuaRocks 3.12.2; got: " + version)

    with tempfile.TemporaryDirectory(prefix="require-lens-luarocks-") as temporary:
        root = Path(temporary)
        home = root / "home"
        home.mkdir()
        old_tree = root / "old-tree"
        new_tree = root / "new-tree"
        trees = [old_tree, new_tree]
        write_config(root / "config-old-first.lua", trees)
        write_config(root / "config-new-first.lua", list(reversed(trees)))
        old_source = root / "source-1.0"
        new_source = root / "source-2.0"
        old_rockspec = write_rock(old_source, "1.0-1", "old")
        new_rockspec = write_rock(new_source, "2.0-1", "new")
        base_env = {
            "HOME": str(home),
            "LC_ALL": "C",
            "LUA_CPATH": "",
            "LUA_PATH": str(share / "?.lua"),
            "LUAROCKS_CONFIG": str(root / "config-old-first.lua"),
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        }
        check_project_rock(lua, luarocks, repo, root, base_env)
        for tree, source, rockspec in (
            (old_tree, old_source, old_rockspec),
            (new_tree, new_source, new_rockspec),
        ):
            run(
                [str(luarocks), "--no-project", "--lua-version=5.4",
                 "--tree=" + str(tree), "make", str(rockspec)],
                cwd=source,
                env=base_env,
            )

        run_script = REPO / "tests/luarocks/run.lua"
        old_first = run_case(lua, repo, share, run_script, root, trees,
                             old_tree, "old", "old-first")
        new_first = run_case(lua, repo, share, run_script, root, trees,
                             new_tree, "new", "new-first")
        print("LuaRocks 3.12.2 two-tree loader and trace: PASS (Lua 5.4)")
        print("  tree order: old, new")
        for line in old_first:
            print("  " + line)
        print("  tree order: new, old")
        for line in new_first:
            print("  " + line)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--lua", type=Path, required=True)
    parser.add_argument("--luarocks", type=Path, required=True)
    parser.add_argument("--luarocks-share", type=Path, required=True)
    parser.add_argument("--repo", type=Path, default=REPO)
    args = parser.parse_args()
    integration(
        args.lua.resolve(), args.luarocks.resolve(),
        args.luarocks_share.resolve(), args.repo.resolve(),
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
