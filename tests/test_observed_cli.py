"""Supervised observations and batch exits, against a real selected Lua."""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

REPO = Path(__file__).resolve().parents[1]


def verify(lua, schema=False, check_limits=True):
    paths = REPO / "docs/schemas"
    if schema:
        from jsonschema import Draft202012Validator
        from referencing import Registry, Resource
        schemas = [json.loads(p.read_text()) for p in paths.glob("*.schema.json")]
        registry = Registry().with_resources((s["$id"], Resource.from_contents(s)) for s in schemas)
        validators = {s["$id"].split("/")[-1]: Draft202012Validator(s, registry=registry)
                      for s in schemas}

    with tempfile.TemporaryDirectory(prefix="require-lens modes ") as temporary:
        cwd = Path(temporary)
        env = os.environ.copy()
        hook = 'assert(io.open("init-ran", "w")):close()'
        for k in list(env):
            if k.startswith(("LUA_PATH", "LUA_CPATH", "LUA_INIT")):
                del env[k]
        env.update({"LUA_PATH": "./?.lua", "LUA_CPATH": "", "LUA_INIT": hook})
        for minor in range(1, 6):
            env["LUA_INIT_5_" + str(minor)] = hook
        bootstrap = cwd / "trusted bootstrap.lua"
        bootstrap.write_text(r'''
io.stdout:write("private startup output\n")
io.stderr:write("private startup diagnostic\n")
assert(io.open("startup-ran", "w")):close()
package.preload["app.inner"] = function() return 42 end
package.preload["app.module"] = function()
  assert(io.open("loader-ran", "w")):close()
  return require("app.inner")
end
package.preload["raises"] = function() error("private exception") end
''', encoding="utf-8")
        shell = [str(REPO / "bin/require-lens")]
        portable = [sys.executable, "-I", "-S", str(REPO / "bin/require-lens.py")]

        def run(*args, code=0, test_env=env, launch=shell):
            res = subprocess.run(launch + ["--lua", str(lua)] + list(map(str, args)),
                                 env=test_env, cwd=cwd, capture_output=True, timeout=18)
            if res.returncode != code:
                raise AssertionError((args, res.returncode, res.stdout[:500], res.stderr[:500]))
            if code != 2:
                assert not res.stderr, (args, res.stderr)
            return res

        def report(*args, code=0, **kwargs):
            result = run("--format", "json", *args, code=code, **kwargs)
            data = json.loads(result.stdout)
            if schema:
                operation = data.get("operation")
                name = ("batch-v1" if operation == "inspect-modules" else
                        "observation-v1" if operation else "snapshot-v2")
                validators["require-lens-" + name + ".schema.json"].validate(data)
            return data

        for launcher in (shell, portable):
            doctor = report("--doctor", launch=launcher)
            assert doctor["outcome"] == "available" and doctor["suppressed_init_count"] == 6
            assert doctor["searcher_slots"] >= 1
            snapshot = json.loads(run("--snapshot", launch=launcher).stdout)
            assert snapshot["context"]["working_directory"]["value"] == temporary
            assert not (cwd / "init-ran").exists()
            redacted_doctor = report("--redact", "--doctor", launch=launcher)
            assert redacted_doctor["runtime"] == "<runtime>"

        snapshot = report("--snapshot", "--startup", bootstrap)
        assert snapshot["limits"]["truncated"] is False
        assert snapshot["context"]["working_directory"]["state"] == "unavailable"
        assert any(e["name"] == "app.module" for e in snapshot["package"]["preload"])
        saved = cwd / "snapshot.json"
        saved.write_text(json.dumps(snapshot))
        compared = run("--compare-snapshots", saved, saved, "--format", "json", code=3)
        assert json.loads(compared.stdout)["outcome"] == "incomplete"
        safe = report("--snapshot", "--redact", "--startup", bootstrap)
        public = json.dumps(safe)
        assert safe["redacted"] and safe["package"]["path"] == "<redacted>"
        assert "app.module" not in public and temporary not in public
        assert safe["context"]["working_directory"]["state"] == "unavailable"
        assert (cwd / "startup-ran").is_file() and not (cwd / "loader-ran").exists()
        probe = report("--probe-searchers", "app.module", "--startup", bootstrap)
        assert probe["outcome"] == "loader-selected" and probe["selected"] == 1
        assert not (cwd / "loader-ran").exists()
        assert report("--probe-searchers", "math")["outcome"] == "already-loaded"
        assert report("--probe-searchers", "not_a_fixture", code=1)["outcome"] == "not-found"
        trace = report("--trace-load", "app.module", "--startup", bootstrap)
        assert trace["outcome"] == "returned" and trace["first_return_type"] == "number"
        assert (cwd / "loader-ran").is_file() and not trace["truncated"]
        assert any(e.get("module") == "app.inner" and e["kind"] == "loader-start"
                   for e in trace["events"])
        redacted = report("--trace-load", "app.module", "--startup", bootstrap, "--redact")
        encoded = json.dumps(redacted)
        assert "app." not in encoded and "private" not in encoded
        failure = report("--trace-load", "raises", "--startup", bootstrap, "--redact", code=1)
        assert failure["outcome"] == "raised" and failure["error_type"] == "string"
        assert "private" not in json.dumps(failure)
        assert run("--trace-load", "math").stdout.startswith(b"trace-load: math (returned)")
        for bad in (("--startup", bootstrap, "app.module"), ("--doctor", "--startup", bootstrap),
                    ("--probe-searchers", ""), ("--trace-load",),
                    ("--snapshot", "--dependency-graph"), ("--trace-load", "math", "--timeout", "0"),
                    ("--modules", "math", "--startup", bootstrap), ("--modules", "math", "--native-dependencies"), ("--snapshot", "--modules", "math")):
            assert not run(*bad, code=2).stdout
        for launcher in (shell, portable):
            data = report("--modules", "math", "not_a_fixture", code=1, launch=launcher)
            assert [r["exit_code"] for r in data["results"]] == [0, 1]
            assert [r["report"]["module"] for r in data["results"]] == ["math", "not_a_fixture"]
            assert all(r["report"]["schema_version"] == 1 for r in data["results"])
            for flag, version in (("--source-dependencies", 2), ("--dependency-graph", 3)):
                shared = report("--redact", flag, "--modules", "math", launch=launcher)
                item = shared["results"][0]["report"]
                assert item["schema_version"] == version and item["redacted"]
                assert item["module"].startswith("__rl_redacted_module_")
        assert not (cwd / "init-ran").exists()
        if schema:
            validator = validators["require-lens-observation-v1.schema.json"]
            assert not validator.is_valid({**redacted, "module": "private-name"})
            assert not validator.is_valid({**redacted, "program_output": "unexpected"})
            assert not validator.is_valid({**failure, "return_count": 1})
            missing_type = dict(trace)
            del missing_type["first_return_type"]
            assert not validator.is_valid(missing_type)

        if not check_limits:
            return

        original = bootstrap.read_text()
        bootstrap.write_text('''
for i = 1, 1200 do package.preload["leaf" .. i] = function() return true end end
package.preload.root = function() for i = 1, 300 do require("leaf" .. i) end end
''')
        capped = report("--snapshot", "--startup", bootstrap, code=3)
        assert capped["limits"]["preload_truncated"]
        capped = report("--trace-load", "root", "--startup", bootstrap, code=3)
        assert capped["outcome"] == "returned" and capped["truncated"] and len(capped["events"]) == 1024
        bootstrap.write_text('''
local slots = package.searchers or package.loaders
for i = 1, 260 do slots[i] = function() return nil end end
''')
        capped = report("--probe-searchers", "missing", "--startup", bootstrap, code=3)
        assert capped["outcome"] == "uncertain" and len(capped["searchers"]) == 256

        bootstrap.write_text(original + '\n_VERSION="private build"; package.path="private path"; '
                             'package.cpath="private cpath"; package.config="private config"')
        safe = report("--snapshot", "--redact", "--startup", bootstrap)
        assert "private" not in json.dumps(safe).replace("private originals", "")
        bootstrap.write_text('io.stdout:write("private stdout"); io.stderr:write("private stderr"); '
                             'error("private failure")')
        res = run("--trace-load", "math", "--startup", bootstrap, "--redact", code=2)
        assert not res.stdout and b"private" not in res.stderr
        bootstrap.write_text('io.stdout:write(string.rep("p", 100000))')
        res = run("--snapshot", "--startup", bootstrap, code=2)
        assert not res.stdout and b"output limit" in res.stderr and b"p" * 64 not in res.stderr
        bootstrap.write_text('os.exit(0)')
        assert not run("--snapshot", "--startup", bootstrap, code=2).stdout
        bootstrap.write_text('os.execute("sleep 10")')
        start = time.monotonic()
        res = run("--snapshot", "--redact", "--startup", bootstrap, "--timeout", "1", code=2)
        assert not res.stdout and b"time limit" in res.stderr
        assert time.monotonic() - start < 5
        bootstrap.write_text('assert(io.open("waiting", "w")):close(); '
                             'os.execute("sleep 1; touch late-marker")')
        proc = subprocess.Popen(shell + ["--lua", str(lua), "--snapshot", "--startup", str(bootstrap)],
                                cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for _ in range(200):
                if (cwd / "waiting").exists():
                    break
                time.sleep(0.01)
            assert (cwd / "waiting").exists()
            proc.send_signal(signal.SIGTERM)
            out, _ = proc.communicate(timeout=3)
            assert not out and proc.returncode == 128 + signal.SIGTERM
            time.sleep(1.1)
            assert not (cwd / "late-marker").exists()
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--lua", type=Path, default=REPO / ".deps/lua-5.4.8/bin/lua")
    parser.add_argument("--schema", action="store_true")
    parser.add_argument("--skip-limits", action="store_true",
                        help="skip timeout/cancellation checks when repeating on further runtimes")
    args = parser.parse_args()
    verify(args.lua.resolve(), args.schema, not args.skip_limits)
    print("Observed CLI and batch checks passed:", args.lua)
