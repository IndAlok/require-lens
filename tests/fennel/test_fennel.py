"""Run the real Fennel integration fixture with a pinned Lua interpreter."""
from __future__ import annotations

import argparse
import subprocess
import sys
import tempfile
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]
FENNEL_SOURCE = REPO / ".deps" / "fennel-1.6.1"
FENNEL_LUA = FENNEL_SOURCE / "fennel.lua"


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def run(lua: Path, work: Path, verbose: bool = False) -> None:
    source = work / "source"
    cache = work / "cache"
    cache.mkdir(parents=True, exist_ok=True)
    write(source / "demo" / "baseline.fnl", '"upstream-fennel"\n')
    write(source / "demo" / "cacheable.fnl",
          '(import-macros {: twice} :demo.macros)\n(twice 3)\n')
    write(source / "demo" / "macros.fnl",
          '{:twice (fn [x] `(+ ,x ,x))}\n')

    env = {
        "LC_ALL": "C",
        "PATH": "/usr/bin:/bin",
        "HOME": str(work / "home"),
        "LUA_PATH": "",
        "LUA_CPATH": "",
        "FENNEL_MACRO_PATH": str(source / "?.fnl"),
    }
    command = [
        str(lua),
        str(REPO / "tests" / "fennel" / "run.lua"),
        str(REPO), str(work), str(FENNEL_LUA),
    ]
    if verbose:
        command.append("--verbose")
    process = subprocess.run(
        command,
        cwd=str(work),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=30,
        check=False,
    )
    if process.returncode != 0:
        raise AssertionError(
            "Fennel fixture failed under %s (exit %d):\n%s\n%s" %
            (lua, process.returncode,
             process.stdout.decode("utf-8", "replace"),
             process.stderr.decode("utf-8", "replace"))
        )
    expected_lines = []
    if verbose:
        expected_lines.extend([
            "  stock Fennel searcher: loaded demo.baseline",
            "  custom searcher #3: compiled demo.cacheable -> 6",
            "  second require: cache hit -> 6",
            "  changed macro with old macro cached: bypass -> 6",
            "  after clearing Fennel macro cache: recompiled -> 9",
        ])
    expected_lines.append("fennel integration: PASS " + _runtime_name(lua) + " / 1.6.1")
    expected = ("\n".join(expected_lines) + "\n").encode()
    if process.stdout != expected:
        raise AssertionError("unexpected Fennel fixture output: %r" % process.stdout)
    if process.stderr:
        raise AssertionError(process.stderr.decode("utf-8", "replace"))
    if verbose:
        sys.stdout.write(process.stdout.decode("utf-8"))


def _runtime_name(lua: Path) -> str:
    process = subprocess.run(
        [str(lua), "-e", "io.write(_VERSION)"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=10,
        check=False,
    )
    if process.returncode != 0:
        raise AssertionError(process.stderr.decode("utf-8", "replace"))
    return process.stdout.decode("ascii")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--lua", required=True, type=Path)
    parser.add_argument("--work", type=Path)
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()
    args.lua = args.lua.resolve()
    if not args.lua.is_file():
        parser.error("Lua interpreter does not exist: %s" % args.lua)
    if not FENNEL_LUA.is_file():
        parser.error("run make bootstrap first; missing %s" % FENNEL_LUA)
    if args.work is None:
        with tempfile.TemporaryDirectory(prefix="require-lens-fennel-") as temp:
            run(args.lua, Path(temp), args.verbose)
    else:
        args.work = args.work.resolve()
        run(args.lua, args.work, args.verbose)
    if not args.verbose:
        print("Fennel API and cache lifecycle: PASS (%s)" % _runtime_name(args.lua))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
