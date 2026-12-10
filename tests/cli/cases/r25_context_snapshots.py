from __future__ import annotations

import json
from pathlib import Path
import sys

from rl_harness import REPO, base_env, launcher, lua_bin, run as run_process


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    diagnostics = REPO / "src" / "diagnostics.lua"
    script = tmp / "snapshot-context.lua"
    script.write_text(
        "local rl = dofile(arg[1])\n"
        "local package_before = package\n"
        "local path_before = rawget(package, 'path')\n"
        "local cpath_before = rawget(package, 'cpath')\n"
        "local loaded_before = rawget(package, 'loaded')\n"
        "local preload_before = rawget(package, 'preload')\n"
        "local field = rl.describe_searchers().field\n"
        "local searchers_before = rawget(package, field)\n"
        "local calls = { searcher = 0, preload = 0 }\n"
        "local name = 'require_lens_context_fixture'\n"
        "rawset(rawget(package, 'loaded'), name, nil)\n"
        "rawset(rawget(package, 'preload'), name, function() "
        "calls.preload = calls.preload + 1 end)\n"
        "rawset(rawget(package, field), 1, function() "
        "calls.searcher = calls.searcher + 1 end)\n"
        "rawset(package, 'path', '/synthetic/private-home/?.lua')\n"
        "local env = { LUA_PATH = false, LUA_CPATH = false }\n"
        "for minor = 1, 5 do env['LUA_PATH_5_'..minor] = false; "
        "env['LUA_CPATH_5_'..minor] = false end\n"
        "local runtime = rl.snapshot().runtime\n"
        "local rule = runtime.implementation and "
        "runtime.implementation:sub(1, 7) == 'LuaJIT ' and 'generic-only' "
        "or (runtime.version == 'Lua 5.1' and 'generic-only' "
        "or 'versioned-before-generic')\n"
        "if rule == 'generic-only' then env.LUA_PATH = '/generic/?.lua' "
        "else env['LUA_PATH_5_'..runtime.version:sub(-1)] = "
        "'/versioned/?.lua' end\n"
        "local snapshot = assert(rl.snapshot_context({ cwd = "
        "'/synthetic/private-home/project', environment = env }, "
        "{ include_debug_metadata = true }))\n"
        "assert(snapshot.context.complete)\n"
        "assert(snapshot.context.environment.path_rules.rule == rule)\n"
        "assert(snapshot.package.path == '/synthetic/private-home/?.lua')\n"
        "assert(calls.searcher == 0 and calls.preload == 0)\n"
        "assert(package == package_before and rawget(package, 'path') == "
        "'/synthetic/private-home/?.lua')\n"
        "assert(rawget(package, 'cpath') == cpath_before)\n"
        "assert(rawget(package, 'loaded') == loaded_before)\n"
        "assert(rawget(package, 'preload') == preload_before)\n"
        "assert(rawget(package, field) == searchers_before)\n"
        "local encoded = assert(rl.encode_snapshot(snapshot))\n"
        "local decoded = assert(rl.decode_snapshot(encoded))\n"
        "assert(decoded.schema_version == 2)\n"
        "local changed_env = {}\n"
        "for key, value in pairs(env) do changed_env[key] = value end\n"
        "if rule == 'generic-only' then changed_env.LUA_PATH = '/changed/?.lua' "
        "else changed_env['LUA_PATH_5_'..runtime.version:sub(-1)] = "
        "'/changed/?.lua' end\n"
        "local changed = assert(rl.snapshot_context({ cwd = "
        "'/synthetic/private-home/project', environment = changed_env }))\n"
        "changed.package.loaded[#changed.package.loaded+1] = "
        "{ name = 'private.module', value_type = 'table', truthy = true }\n"
        "local different = assert(rl.compare_snapshots(snapshot, changed))\n"
        "assert(different.outcome == 'different')\n"
        "local partial = assert(rl.snapshot_context({ cwd = '/tmp' }))\n"
        "local incomplete = assert(rl.compare_snapshots(snapshot, partial))\n"
        "assert(incomplete.outcome == 'incomplete')\n"
        "local redaction_input = assert(rl.decode_snapshot(encoded))\n"
        "redaction_input.package.loaded[#redaction_input.package.loaded+1] = "
        "{ name = 'private.module', value_type = 'table', truthy = true }\n"
        "local redacted = assert(rl.redact_snapshot(redaction_input, "
        "{ path_prefixes = {'/synthetic/private-home'} }))\n"
        "local redacted_json = assert(rl.encode_snapshot(redacted))\n"
        "io.write(assert(rl.encode_json({ snapshot = snapshot, changed = changed, "
        "partial = partial, redacted = redacted, redacted_json = redacted_json })))\n",
        encoding="utf-8",
    )
    process = run_process([lua_bin(version), str(script), str(diagnostics)],
                          env=base_env(), cwd=tmp, timeout=15)
    assert process.returncode == 0, process.stderr.decode("utf-8", "replace")
    result = json.loads(process.stdout.decode("utf-8"))
    assert result["snapshot"]["schema_version"] == 2
    assert result["snapshot"]["context"]["complete"] is True
    assert result["changed"]["context"]["environment"]["variables"]
    assert result["partial"]["context"]["complete"] is False
    assert result["redacted"]["redacted"] is True
    encoded = result["redacted_json"]
    assert "/synthetic/private-home" not in encoded
    assert "private.module" not in encoded
    assert "<redacted-path-1>" in encoded
    assert "<module-1>" in encoded

    left = tmp / "context-left.json"
    right = tmp / "context-right.json"
    partial = tmp / "context-partial.json"
    left.write_text(json.dumps(result["snapshot"]), encoding="utf-8")
    right.write_text(json.dumps(result["changed"]), encoding="utf-8")
    partial.write_text(json.dumps(result["partial"]), encoding="utf-8")
    for launcher_path in (launcher(), REPO / "bin" / "require-lens.py"):
        command = [str(launcher_path), "--lua", str(lua_bin(version)),
                   "--compare-snapshots", str(left), str(right), "--format", "json",
                   "--redact"]
        if launcher_path.suffix == ".py":
            command.insert(0, sys.executable)
        compared = run_process(command, env=base_env(), cwd=tmp, timeout=15)
        assert compared.returncode == 1, compared.stderr.decode("utf-8", "replace")
        comparison = json.loads(compared.stdout.decode("utf-8"))
        assert comparison["outcome"] == "different"
        assert comparison["redacted"] is True
        assert "private.module" not in compared.stdout.decode("utf-8")

        command = [str(launcher_path), "--lua", str(lua_bin(version)),
                   "--compare-snapshots", str(left), str(partial), "--format", "json"]
        if launcher_path.suffix == ".py":
            command.insert(0, sys.executable)
        incomplete = run_process(command, env=base_env(), cwd=tmp, timeout=15)
        assert incomplete.returncode == 3
        assert json.loads(incomplete.stdout.decode("utf-8"))["outcome"] == "incomplete"
    subcases.append({"id": "R25.context-snapshot", "status": "pass",
                     "detail": "v2 context, CLI comparison, redaction, and passive-state invariants"})
