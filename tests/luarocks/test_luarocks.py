"""Exercise LuaRocks' real two-tree loader in a disposable Lua 5.4 process."""
from __future__ import annotations

import argparse
import os
import re
import signal
import subprocess
import tempfile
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
    return output.rstrip("\n").splitlines()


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
