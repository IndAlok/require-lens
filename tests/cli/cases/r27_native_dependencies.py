import json
from pathlib import Path
import subprocess

from rl_harness import REPO, base_env, launcher, lua_bin, oracle


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    libs = tmp / "libraries"
    libs.mkdir()
    alternative = tmp / "alternate"
    alternative.mkdir()
    version_map = tmp / "version.map"
    version_map.write_text("LENS_1 { global: lens_value; local: *; };\n")
    root, mid, leaf = tmp / "chain.so", libs / "libmiddle.so", libs / "libleaf.so"

    def build(path, source, *flags):
        subprocess.run(["cc", "-fPIC", "-shared", "-nostdlib", "-Wl,-soname," + path.name,
                        "-x", "c", "-", "-o", str(path), *flags], input=source.encode(),
                       cwd=tmp, check=True)

    build(leaf, "int leaf(void) { return 37; }")
    build(mid, "extern int leaf(void); int lens_value(void) { return leaf(); }",
          "-L" + str(libs), "-lleaf", "-Wl,--version-script=" + str(version_map))
    source = "extern int lens_value(void); int luaopen_chain(void *s) { return lens_value() != 37; }"

    env = {**base_env(), "LUA_PATH": "./none/?.lua", "LUA_CPATH": "./?.so"}
    options = ["--lua", str(lua_bin(version)), "--format", "json", "--native-dependencies"]

    def scan(*extra, portable=False, overrides=None):
        cmd = ["python3", "-I", "-S", REPO / "bin" / "require-lens.py"] if portable else [launcher()]
        result = subprocess.run([*cmd, *options, *extra, "chain"], cwd=tmp,
                                env={**env, **(overrides or {})}, capture_output=True, timeout=20)
        assert result.returncode == 0, (result.stdout, result.stderr)
        return json.loads(result.stdout)

    def actual(expect):
        loaded = oracle(version, "assert(require('chain') == true)", env_extra=env, cwd=tmp)
        assert (loaded.returncode == 0) == expect, (loaded.stdout, loaded.stderr)

    build(root, source, "-L" + str(libs), "-lmiddle", "-Wl,--disable-new-dtags,-rpath,$ORIGIN/libraries")
    actual(True)
    report = scan()
    assert scan(portable=True) == report
    assert report["model"] == "static-candidates"
    assert any(e["needed"] == "libleaf.so" and e["state"] == "candidate"
               and e["source"] == "ancestor_rpath" for e in report["edges"])
    symbols = [(s["role"], s.get("version")) for s in report["symbols"] if s["name"] == "lens_value"]
    assert ("import", "@LENS_1") in symbols and ("definition", "@@LENS_1") in symbols, symbols
    subcases.append({"id": "R27.transitive", "status": "pass",
                     "detail": "both launchers report inherited paths and actual symbol version labels"})

    build(root, source, "-L" + str(libs), "-lmiddle", "-Wl,--enable-new-dtags,-rpath,$ORIGIN/libraries")
    actual(False)
    assert any(e["needed"] == "libleaf.so" and e["state"] == "unresolved" for e in scan()["edges"])
    build(leaf, "int leaf(void) { return 37; }", "-L" + str(libs), "-Wl,--no-as-needed", "-lmiddle",
          "-Wl,-rpath,$ORIGIN")
    (alternative / mid.name).symlink_to(mid)
    paths = str(libs) + ":" + str(alternative)
    branches = scan(overrides={"LD_LIBRARY_PATH": paths})
    assert any(e["state"] == "cycle" for e in branches["edges"])
    assert any(e["state"] == "seen" for e in branches["edges"])
    assert any(e["state"] == "missing" for e in branches["edges"])
    redacted = json.dumps(scan("--redact", overrides={"LD_LIBRARY_PATH": paths}))
    for secret in (str(tmp), "leaf", "libmiddle", "lens_value", "LENS_1", "chain.so"):
        assert secret not in redacted, (secret, redacted)
    subcases.append({"id": "R27.alternatives", "status": "pass",
                     "detail": "RUNPATH is direct-only; environment alternatives, cycle and redaction verified"})
