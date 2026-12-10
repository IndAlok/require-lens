"""Run the cooperative Neovim adapter in clean, isolated real editor processes."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
SUPPORTED = {"0.12.6", "0.13.0"}


def run(command: list[str], *, env: dict[str, str], timeout: int = 20,
        check: bool = True, error_file: Path | None = None) -> str:
    process = subprocess.Popen(
        command,
        cwd=str(ROOT),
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
        raise AssertionError("Neovim test process timed out")
    text = output.decode("utf-8", "replace")
    if len(output) > 1024 * 1024:
        raise AssertionError("Neovim test output exceeded 1 MiB")
    if check and process.returncode != 0:
        if error_file is not None and error_file.is_file():
            detail = error_file.read_text(encoding="utf-8", errors="replace")
            raise AssertionError(detail)
        raise AssertionError(
            "Neovim test failed (%d):\n%s" % (process.returncode, text[-8000:])
        )
    if not check and process.returncode != 0:
        if error_file is not None and error_file.is_file():
            detail = error_file.read_text(encoding="utf-8", errors="replace")
            raise AssertionError(detail)
        return "[process exited %d]\n%s" % (process.returncode, text[-8000:])
    return text


def source_module(value: str, marker_line: str) -> str:
    return (
        "local path = assert(os.getenv('REQUIRE_LENS_MARKER'))\n"
        "local file = assert(io.open(path, 'ab'))\n"
        "file:write(%r)\n"
        "file:close()\n"
        "return %r\n"
    ) % (marker_line + "\n", value)


def integration(nvim: Path) -> None:
    version_output = run(
        [str(nvim), "--version"], env={"PATH": "/usr/bin:/bin"}, timeout=10)
    version_match = re.search(r"^NVIM v([0-9]+\.[0-9]+\.[0-9]+)$",
                              version_output, re.MULTILINE)
    if not version_match or version_match.group(1) not in SUPPORTED:
        raise ValueError("expected Neovim %s, got:\n%s" %
                         (", ".join(sorted(SUPPORTED)), version_output[:500]))
    version = version_match.group(1)

    with tempfile.TemporaryDirectory(prefix="require-lens-neovim-") as temporary:
        root = Path(temporary)
        first = root / "runtime first"
        second = root / "runtime second"
        for runtime in (first, second):
            (runtime / "lua").mkdir(parents=True)
        cache = root / "cache" / "nvim-luac"
        module = "rl_neovim_fixture"
        pattern_module = "rl_neovim_pattern_fixture"
        top_module = "rl_neovim_top_fixture"
        cache_module = "rl_neovim_cache_fixture"
        cache_pattern_module = "rl_neovim_cache_pattern_fixture"
        cache_top_module = "rl_neovim_cache_top_fixture"
        (first / "lua" / (module + ".lua")).write_text(
            source_module("first", "default"), encoding="utf-8")
        (second / "lua" / (module + ".lua")).write_text(
            source_module("second", "shadowed"), encoding="utf-8")
        (first / "lua" / pattern_module).mkdir()
        (first / "lua" / pattern_module / "init.lua").write_text(
            source_module("pattern-first-init", "pattern-first-init"),
            encoding="utf-8")
        (second / "lua" / (pattern_module + ".lua")).write_text(
            source_module("pattern-second-flat", "pattern-second-flat"),
            encoding="utf-8")
        (first / "lua" / top_module).mkdir()
        (first / "lua" / (top_module + ".lua")).write_text(
            source_module("top-flat", "top-flat"), encoding="utf-8")
        (first / "lua" / top_module / "init.lua").write_text(
            source_module("top-init", "top-init"), encoding="utf-8")
        (first / "lua" / (cache_module + ".lua")).write_text(
            source_module("cached-first", "cached"), encoding="utf-8")
        (second / "lua" / (cache_module + ".lua")).write_text(
            source_module("cached-second", "cache-shadowed"), encoding="utf-8")
        (first / "lua" / cache_pattern_module).mkdir()
        (first / "lua" / cache_pattern_module / "init.lua").write_text(
            source_module("cache-pattern-first-init", "cache-pattern-first-init"),
            encoding="utf-8")
        (second / "lua" / (cache_pattern_module + ".lua")).write_text(
            source_module("cache-pattern-second-flat", "cache-pattern-second-flat"),
            encoding="utf-8")
        (first / "lua" / cache_top_module).mkdir()
        (first / "lua" / (cache_top_module + ".lua")).write_text(
            source_module("cache-top-flat", "cache-top-flat"), encoding="utf-8")
        (first / "lua" / cache_top_module / "init.lua").write_text(
            source_module("cache-top-init", "cache-top-init"), encoding="utf-8")

        script = ROOT / "tests/neovim/run.lua"
        diagnostics = ROOT / "src/diagnostics.lua"
        adapter = ROOT / "examples/adapters/neovim.lua"
        env = {
            "PATH": "/usr/bin:/bin",
            "HOME": str(root / "home"),
            "XDG_CONFIG_HOME": str(root / "config"),
            "XDG_DATA_HOME": str(root / "data"),
            "XDG_STATE_HOME": str(root / "state"),
            "XDG_CACHE_HOME": str(root / "xdg-cache"),
            "LC_ALL": "C",
            "REQUIRE_LENS_NEOVIM_SCRIPT": str(script),
            "REQUIRE_LENS_DIAGNOSTICS": str(diagnostics),
            "REQUIRE_LENS_ADAPTER": str(adapter),
            "REQUIRE_LENS_RTP_FIRST": str(first),
            "REQUIRE_LENS_RTP_SECOND": str(second),
            "REQUIRE_LENS_CACHE": str(cache),
        }
        for mode in ("default", "cached"):
            marker = root / ("module-ran-" + mode + ".txt")
            error_file = root / ("nvim-error-" + mode + ".txt")
            env["REQUIRE_LENS_MODE"] = mode
            env["REQUIRE_LENS_NEOVIM_ERROR"] = str(error_file)
            env["REQUIRE_LENS_MARKER"] = str(marker)
            output = run(
                [str(nvim), "--headless", "-u", "NONE", "--noplugin", "-i", "NONE",
                 "-n", "-c", "lua dofile(vim.env.REQUIRE_LENS_NEOVIM_SCRIPT)"],
                env=env,
                check=False,
                error_file=error_file,
            )
            if "Neovim " + mode + " loader: PASS" not in output:
                raise AssertionError("Neovim fixture did not report success:\n" + output[-8000:])
            expected_markers = (["default", "pattern-first-init", "top-flat"] if mode == "default"
                                else ["default", "pattern-first-init", "top-flat", "cached",
                                      "cache-pattern-first-init", "cache-top-init"])
            if marker.read_text(encoding="utf-8").splitlines() != expected_markers:
                raise AssertionError(
                    "unexpected target execution markers for %s: %r (expected %r)" %
                    (mode, marker.read_text(encoding="utf-8").splitlines(),
                     expected_markers))
            print("Neovim %s %s loader integration: PASS" % (version, mode))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--nvim", type=Path, required=True)
    args = parser.parse_args()
    if not args.nvim.is_file():
        parser.error("Neovim executable does not exist: %s" % args.nvim)
    integration(args.nvim.resolve())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
