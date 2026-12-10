#!/usr/bin/env python3
"""Build pinned stock Lua and test the portable archive from a clean directory."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile
from unittest.mock import patch

from package_content import public_files

ROOT = Path(__file__).resolve().parents[1]
WINDOWS = os.name == "nt"
ARCHIVE_MEMBER_LIMIT = 512
ARCHIVE_BYTE_LIMIT = 32 * 1024 * 1024
SOURCE_ARCHIVE_DOWNLOAD_LIMIT = 4 * 1024 * 1024


def extract_source_archive(archive_path, destination):
    """Extract the pinned Lua source tarball with Python 3.9-compatible checks."""
    destination.mkdir(parents=True, exist_ok=False)
    root = destination.resolve()
    with tarfile.open(archive_path, mode="r:gz") as archive:
        members = []
        for member in archive:
            members.append(member)
            if len(members) > ARCHIVE_MEMBER_LIMIT:
                raise ValueError("source archive exceeds the member limit")
        paths = {}
        total_size = 0
        for member in members:
            name = member.name
            path = PurePosixPath(name)
            if (not name or "\\" in name or ":" in name or path.is_absolute()
                    or path == PurePosixPath(".")
                    or any(part in ("", ".", "..") for part in path.parts)):
                raise ValueError("source archive contains an unsafe path")
            if not (member.isdir() or member.isfile()):
                raise ValueError("source archive contains a link or special file")
            key = path.as_posix().rstrip("/")
            if not key or key in paths:
                raise ValueError("source archive contains a duplicate path")
            paths[key] = member
            if member.isfile():
                if member.size < 0 or member.size > ARCHIVE_BYTE_LIMIT:
                    raise ValueError("source archive member exceeds the byte limit")
                total_size += member.size
                if total_size > ARCHIVE_BYTE_LIMIT:
                    raise ValueError("source archive exceeds the expanded byte limit")

        file_paths = {name for name, member in paths.items() if member.isfile()}
        for name in paths:
            path = PurePosixPath(name)
            if any(parent.as_posix() in file_paths for parent in path.parents):
                raise ValueError("source archive places a child under a file")
            if name in file_paths and any(other.startswith(name + "/") for other in paths):
                raise ValueError("source archive places a child under a file")

        def safe_target(relative):
            target = root
            for part in PurePosixPath(relative).parts:
                target = target / part
            if not target.resolve().is_relative_to(root):
                raise ValueError("source archive path escapes its destination")
            return target

        for name, member in paths.items():
            if member.isdir():
                target = safe_target(name)
                target.mkdir(parents=True, exist_ok=True)
                if target.is_symlink() or not target.is_dir():
                    raise ValueError("source archive path changed during extraction")

        for name, member in paths.items():
            if not member.isfile():
                continue
            target = safe_target(name)
            target.parent.mkdir(parents=True, exist_ok=True)
            parent = target.parent
            while parent != root:
                if parent.is_symlink() or not parent.is_dir():
                    raise ValueError("source archive path changed during extraction")
                parent = parent.parent
            source = archive.extractfile(member)
            if source is None:
                raise ValueError("source archive member could not be read")
            with source, target.open("xb") as output:
                shutil.copyfileobj(source, output)
            if os.name != "nt":
                target.chmod(member.mode & 0o755)


def verify_source_archive(archive, expected):
    actual = hashlib.sha256(archive.read_bytes()).hexdigest()
    if actual != expected:
        raise ValueError("source archive SHA-256 mismatch")


def build_lua(version, tmp):
    key = version.replace(".", "_")
    expected = re.search(rf"^LUA_{key}_SHA := (\w+)$",
                         (ROOT / "Makefile").read_text(), re.M).group(1)
    name = f"lua-{version}.tar.gz"
    archive = tmp / name
    with urllib.request.urlopen(f"https://www.lua.org/ftp/{name}", timeout=45) as response:
        data = response.read(SOURCE_ARCHIVE_DOWNLOAD_LIMIT + 1)
        if len(data) > SOURCE_ARCHIVE_DOWNLOAD_LIMIT or response.read(1):
            raise ValueError("Lua source archive exceeds the download limit")
        archive.write_bytes(data)
    verify_source_archive(archive, expected)
    extracted = tmp / "source"
    extract_source_archive(archive, extracted)
    source = extracted / f"lua-{version}" / "src"
    files = sorted(p.name for p in source.glob("*.c")
                   if p.name not in {"luac.c", "onelua.c", "ltests.c"})
    lua = tmp / ("lua.exe" if WINDOWS else "lua")
    if WINDOWS:
        command = ["cl.exe", "/nologo", "/O2", "/Fe:" + str(lua), *files]
    else:
        command = ["cc", "-O2", "-DLUA_USE_POSIX", "-DLUA_USE_DLOPEN",
                   "-o", str(lua), *files, "-lm"]
        command += ["-ldl", "-Wl,-E"] if sys.platform == "linux" else ["-Wl,-export_dynamic"]
    subprocess.run(command, cwd=source, check=True)
    return lua


def smoke(lua, extracted, tmp):
    launcher = extracted / "bin/require-lens.py"
    subprocess.run([sys.executable, "-I", "-B", str(ROOT / "tests/test_supervisor_contract.py"),
                    "--launcher", str(launcher), "--lua", str(lua)], check=True, timeout=90)
    diagnostics = extracted / "share/require-lens/diagnostics.lua"
    comparison_schema = extracted / "docs/schemas/require-lens-snapshot-comparison-v1.schema.json"
    if not comparison_schema.is_file():
        raise ValueError("portable archive is missing the snapshot comparison schema")
    context_schema = extracted / "docs/schemas/require-lens-snapshot-v2.schema.json"
    if not context_schema.is_file():
        raise ValueError("portable archive is missing the snapshot v2 schema")
    adapter = extracted / "examples/adapters/fennel_cache.lua"
    neovim_adapter = extracted / "examples/adapters/neovim.lua"
    if not neovim_adapter.is_file():
        raise ValueError("portable archive is missing the Neovim adapter")
    openresty_adapter = extracted / "examples/adapters/openresty.lua"
    if not openresty_adapter.is_file():
        raise ValueError("portable archive is missing the OpenResty adapter")
    first, second = tmp / "app space", tmp / "installed"
    cwd = tmp / "outside"
    for directory in (first, second, cwd):
        directory.mkdir()
    active = subprocess.run([sys.executable, str(launcher), "--lua", str(lua),
                             "--trace-load", "math", "--format", "json"],
                            cwd=cwd, capture_output=True, timeout=20)
    assert active.returncode == 0, active.stderr
    report = json.loads(active.stdout)
    assert report["operation"] == "trace-load" and report["outcome"] == "returned"
    diagnostic_smoke = tmp / "diagnostics-smoke.lua"
    diagnostic_smoke.write_text(
        'local api = dofile(arg[1])\n'
        'assert(api.API_VERSION == 1)\n'
        'local report = api.snapshot()\n'
        'assert(report.observation == "cooperative-live")\n'
        'assert(report.package.available == true)\n'
        'local same = assert(api.compare_snapshots(report, api.snapshot()))\n'
        'assert(same.outcome == "identical")\n'
        'local changed = api.snapshot()\n'
        'changed.package.path = changed.package.path .. ";require-lens-ci"\n'
        'local diff = assert(api.compare_snapshots(report, changed))\n'
        'assert(diff.outcome == "different")\n'
        'for _, item in ipairs(diff.changes) do\n'
        '  if item.path == "/package/path" then assert(item.after == nil) end\n'
        'end\n'
        'local unavailable = { schema_version = 1, observation = "cooperative-live", '
        'runtime = report.runtime, package = { available = false } }\n'
        'assert(api.compare_snapshots(unavailable, unavailable).outcome == "identical")\n'
        'local field = rawget(package, "searchers") and "searchers" or "loaders"\n'
        'local searchers = rawget(package, field)\n'
        'local original = rawget(searchers, 1)\n'
        'local loaded = rawget(package, "loaded")\n'
        'local name = "require_lens_portable_trace_smoke"\n'
        'local prior = rawget(loaded, name)\n'
        'rawset(loaded, name, nil)\n'
        'rawset(searchers, 1, function(module)\n'
        '  if module == name then\n'
        '    return function() rawset(loaded, name, "trace-ok"); return "trace-ok" end\n'
        '  end\n'
        '  return original(module)\n'
        'end)\n'
        'local trace = assert(api.enable_load_trace())\n'
        'local ok, value = pcall(require, name)\n'
        'local stopped = api.disable_trace()\n'
        'rawset(searchers, 1, original)\n'
        'rawset(loaded, name, prior)\n'
        'assert(ok and value == "trace-ok")\n'
        'assert(stopped.restored >= 1 and stopped.changed == 0)\n'
        'local searcher_result, loader_finish\n'
        'for _, event in ipairs(stopped.events) do\n'
        '  if event.kind == "searcher-result" and event.module == name then searcher_result = event end\n'
        '  if event.kind == "loader-finish" and event.module == name then loader_finish = event end\n'
        'end\n'
        'assert(searcher_result and loader_finish)\n'
        'assert(searcher_result.duration_available == true)\n'
        'assert(searcher_result.duration_clock == "process-cpu")\n'
        'assert(type(searcher_result.duration_seconds) == "number" and searcher_result.duration_seconds >= 0)\n'
        'assert(loader_finish.duration_available == true)\n'
        'assert(loader_finish.duration_clock == "process-cpu")\n'
        'assert(type(loader_finish.duration_seconds) == "number" and loader_finish.duration_seconds >= 0)\n'
    )
    diagnostic_env = {key: value for key, value in os.environ.items()
                      if not key.upper().startswith(("LUA_INIT", "LUA_PATH", "LUA_CPATH"))}
    subprocess.run([str(lua), str(diagnostic_smoke), str(diagnostics)],
                   cwd=cwd, env=diagnostic_env, check=True, timeout=15)
    adapter_smoke = tmp / "adapter-smoke.lua"
    adapter_smoke.write_text(
        'local api = dofile(arg[1])\n'
        'local adapter = dofile(arg[2])\n'
        'assert(api.register_adapter(adapter))\n'
        'local result = assert(api.run_adapter(adapter.id, "findings", '
        '{ cache = { status = "corrupt" } }, { allow_execution = true }))\n'
        'assert(result.outcome == "ok")\n'
        'assert(result.data[1].id == "fennel.cache.corrupt")\n'
    )
    subprocess.run([str(lua), str(adapter_smoke), str(diagnostics), str(adapter)],
                   cwd=cwd, env=diagnostic_env, check=True, timeout=15)
    marker = cwd / "INIT-RAN"
    (first / "check.lua").write_text('return "first"\n')
    (second / "check.lua").write_text('return "second"\n')
    env = {key: value for key, value in os.environ.items()
           if not key.upper().startswith(("LUA_INIT", "LUA_PATH", "LUA_CPATH"))}
    path = str(first / "?.lua") + ";" + str(second / "?.lua")
    env.update(LUA_PATH=path, LUA_CPATH=str(cwd / "?.dll"))
    actual = subprocess.check_output(
        [str(lua), "-e", 'print(require("check") == "first")'],
        cwd=cwd, env=env, timeout=15)
    assert actual.strip() == b"true"
    env["LUA_INIT"] = 'io.open("INIT-RAN", "w"):close()'
    command = [sys.executable, str(launcher), "--lua", str(lua), "--format", "json"]

    def scan(name, expected, source_dependencies=False):
        options = ["--source-dependencies"] if source_dependencies else []
        result = subprocess.run([*command, *options, name], cwd=cwd, env=env,
                                capture_output=True, timeout=15)
        assert result.returncode == expected, (result.returncode, result.stdout, result.stderr)
        return json.loads(result.stdout)

    report = scan("check", 0)
    assert Path(report["selected"]["path"]) == first / "check.lua"
    assert any(c["state"] == "shadowed" for c in report["candidates"])
    assert report["runtime"]["init_suppressed"] == ["LUA_INIT"]
    assert not marker.exists()
    assert scan("math", 0)["selected"]["stage"] == "loaded"
    assert scan("absent", 1)["selected"] is None

    snapshot_helper = tmp / "export-snapshot.lua"
    snapshot_helper.write_text(
        'local api = dofile(arg[1])\n'
        'io.write(assert(api.snapshot_json()))\n', encoding="utf-8")
    snapshot_bytes = subprocess.check_output(
        [str(lua), "--", str(snapshot_helper), str(diagnostics)],
        cwd=cwd, env=diagnostic_env, timeout=15)
    context_helper = tmp / "export-context-snapshot.lua"
    context_helper.write_text(
        'local api = dofile(arg[1])\n'
        'local env = { LUA_PATH = false, LUA_CPATH = false }\n'
        'for minor = 1, 5 do env["LUA_PATH_5_"..minor] = false; '
        'env["LUA_CPATH_5_"..minor] = false end\n'
        'env.LUA_PATH_5_4 = "/portable/private-home/?.lua"\n'
        'local context = { cwd = "/portable/private-home/project", environment = env }\n'
        'local snapshot = assert(api.snapshot_context(context))\n'
        'local redacted = assert(api.redact_snapshot(snapshot, '
        '{ path_prefixes = { "/portable/private-home" } }))\n'
        'io.write(assert(api.encode_json({ snapshot = snapshot, redacted = redacted })))\n',
        encoding="utf-8")
    context_bytes = subprocess.check_output(
        [str(lua), "--", str(context_helper), str(diagnostics)],
        cwd=cwd, env=diagnostic_env, timeout=15)
    context_report = json.loads(context_bytes.decode("utf-8"))
    assert context_report["snapshot"]["schema_version"] == 2
    assert context_report["snapshot"]["context"]["complete"] is True
    redacted_context = json.dumps(context_report["redacted"])
    assert "/portable/private-home" not in redacted_context
    assert context_report["redacted"]["redacted"] is True
    left_snapshot = tmp / "before snapshot.json"
    right_snapshot = tmp / "after snapshot.json"
    left_snapshot.write_bytes(snapshot_bytes)
    right_state = json.loads(snapshot_bytes.decode("utf-8"))
    right_state["package"]["path"] += ";portable-ci/?.lua"
    right_state["package"]["loaded"].append({
        "name": "portable_ci_private_module", "value_type": "table", "truthy": True,
    })
    right_snapshot.write_text(json.dumps(right_state), encoding="utf-8")
    compare_marker = tmp / "COMPARE-INIT-RAN"
    compare_env = dict(env)
    compare_env["LUA_INIT"] = 'local f=assert(io.open("%s","w")); f:close()' % compare_marker
    compared = subprocess.run(
        [sys.executable, str(launcher), "--lua", str(lua), "--compare-snapshots",
         str(left_snapshot), str(right_snapshot), "--format", "json", "--redact"],
        cwd=cwd, env=compare_env, capture_output=True, timeout=20)
    assert compared.returncode == 1, (compared.stdout, compared.stderr)
    comparison = json.loads(compared.stdout.decode("utf-8"))
    assert comparison["outcome"] == "different"
    assert comparison["redacted"] is True
    assert "portable_ci_private_module" not in compared.stdout.decode("utf-8")
    assert not compare_marker.exists(), "snapshot comparison executed LUA_INIT"
    if os.name == "posix":
        shell_env = dict(compare_env)
        shell_env["PATH"] = (str(Path(sys.executable).parent) + os.pathsep
                             + shell_env.get("PATH", ""))
        shell_comparison = subprocess.run(
            [str(ROOT / "bin/require-lens"), "--lua", str(lua),
             "--compare-snapshots", str(left_snapshot), str(right_snapshot),
             "--format", "json", "--redact"],
            cwd=cwd, env=shell_env, capture_output=True, timeout=20)
        assert shell_comparison.returncode == 1, (
            shell_comparison.stdout, shell_comparison.stderr)
        shell_report = json.loads(shell_comparison.stdout.decode("utf-8"))
        assert shell_report["redacted"] is True
        assert not compare_marker.exists(), "shell comparison executed LUA_INIT"

    safe_marker = cwd / "SOURCE-RAN"
    (first / "source_safe.lua").write_text(
        '-- require("commented")\n'
        'local dependency = require("portable.dep")\n'
        'local f = assert(io.open("SOURCE-RAN", "w")); f:close(); return true\n'
    )
    (first / "portable").mkdir()
    (first / "portable/dep.lua").write_text(
        'local leaf = require("portable.leaf")\n'
        'local f = assert(io.open("SOURCE-RAN", "w")); f:close(); return leaf\n'
    )
    (first / "portable/leaf.lua").write_text("return true\n")
    safe_report = scan("source_safe", 0, source_dependencies=True)
    assert safe_report["schema_version"] == 2
    assert safe_report["source_analysis"]["literal_requires"] == [
        {"module": "portable.dep", "line": 2}
    ]
    safe_finding = next(f for f in safe_report["findings"] if f["code"] == "LUA_FILE")
    assert "compiler accepted" in safe_finding["evidence"].lower()
    assert not safe_marker.exists(), "portable compile-only check executed source"
    graph_report = subprocess.run(
        [*command, "--dependency-graph", "source_safe"], cwd=cwd, env=env,
        capture_output=True, timeout=15)
    assert graph_report.returncode == 0, (graph_report.stdout, graph_report.stderr)
    graph = json.loads(graph_report.stdout)
    assert graph["schema_version"] == 3
    assert graph["dependency_graph"]["complete"] is False
    assert graph["dependency_graph"]["nodes"][1]["module"] == "portable.dep"
    assert not safe_marker.exists(), "portable graph inspection executed source"
    recursive = subprocess.run(
        [*command, "--dependency-graph-depth", "2", "source_safe"],
        cwd=cwd, env=env, capture_output=True, timeout=15)
    assert recursive.returncode == 0, (recursive.stdout, recursive.stderr)
    recursive_report = json.loads(recursive.stdout)
    recursive_graph = recursive_report["dependency_graph"]
    assert recursive_report["schema_version"] == 4
    assert recursive_graph["source_scans"] == 1
    assert [node["module"] for node in recursive_graph["nodes"]] == [
        "source_safe", "portable.dep", "portable.leaf"]
    assert [node["scan_status"] for node in recursive_graph["nodes"]] == [
        "partial", "partial", "depth-limit"]
    assert not safe_marker.exists(), "portable recursive graph executed source"
    (first / "source_bad.lua").write_text("local = not valid Lua\n")
    bad_report = scan("source_bad", 1)
    bad_finding = next(f for f in bad_report["findings"] if f["code"] == "LUA_FILE")
    assert "compiler rejects" in bad_finding["evidence"].lower()
    assert "not valid Lua" not in json.dumps(bad_report)

    portable_script = extracted / "bin/require-lens.py"
    spec = importlib.util.spec_from_file_location("require_lens_portable", portable_script)
    portable = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(portable)
    identity_source = tmp / "identity-source.lua"
    identity_replacement = tmp / "identity-replacement.lua"
    identity_source.write_bytes(b"return 1\n")
    identity_replacement.write_bytes(b"return 2\n")
    assert identity_source.stat().st_size == identity_replacement.stat().st_size
    expected_identity = portable.stat_identity(identity_source.stat())
    original_popen = subprocess.Popen

    def replace_before_compile(*args, **kwargs):
        os.replace(identity_replacement, identity_source)
        return original_popen(*args, **kwargs)

    with patch.object(portable.subprocess, "Popen", side_effect=replace_before_compile):
        changed = portable.compile_source(
            str(identity_source), identity_source.stat().st_size, expected_identity,
            str(lua), extracted / "share/require-lens/compile-probe.lua", diagnostic_env)
    assert changed == ("changed", ""), "portable source check missed a same-size replacement"

    bytecode_tree = tmp / "bytecode"
    bytecode_tree.mkdir()
    bytecode_module = bytecode_tree / "compiled.lua"
    dump_code = (
        'local f = assert(io.open(os.getenv("RL_BYTECODE_OUT"), "wb")); '
        'f:write(string.dump(function() return "portable-bytecode" end)); f:close()'
    )
    dump_env = {key: value for key, value in env.items()
                if not key.upper().startswith(("LUA_INIT", "LUA_PATH", "LUA_CPATH"))}
    dump_env["RL_BYTECODE_OUT"] = str(bytecode_module)
    subprocess.run([str(lua), "-e", dump_code], cwd=cwd,
                   env=dump_env, check=True, timeout=15)
    bytecode_env = dict(env)
    bytecode_env["LUA_PATH"] = str(bytecode_tree / "?.lua")
    actual = subprocess.run(
        [str(lua), "-e", 'assert(require("compiled") == "portable-bytecode")'],
        cwd=cwd, env=bytecode_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        timeout=15, check=False)
    assert actual.returncode == 0, actual.stderr.decode(errors="replace")
    proc = subprocess.run([*command, "compiled"], cwd=cwd, env=bytecode_env,
                          capture_output=True, timeout=15)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    bytecode_report = json.loads(proc.stdout)
    bytecode_finding = next(f for f in bytecode_report["findings"]
                            if f["code"] == "LUA_FILE")
    assert "bytecode header" in bytecode_finding["evidence"].lower()
    assert "remaining chunk was not validated" in bytecode_finding["evidence"]
    shutil.copyfile(lua, cwd / "native.dll")
    # Linux distributions build Lua as ET_EXEC or position-independent ET_DYN.
    info = portable.identity(lua)
    code = 3 if sys.platform == "linux" and info and info[2] == 3 else 1
    report = scan("native", code)
    assert report["selected"]["stage"] == "c"
    if code == 1:
        assert any(f["code"] == "NATIVE_MISMATCH" for f in report["findings"])
    source = tmp / "module.c"
    source.write_text(
        "#ifdef _WIN32\n__declspec(dllexport)\n#endif\n"
        "int luaopen_valid(void *state) { (void)state; return 0; }\n"
    )
    module = cwd / "valid.dll"
    if WINDOWS:
        compiler = ["cl.exe", "/nologo", "/LD", str(source), "/link", "/OUT:" + str(module)]
    else:
        mode = "-bundle" if sys.platform == "darwin" else "-shared"
        compiler = ["cc", mode, "-fPIC", str(source), "-o", str(module)]
    subprocess.run(compiler, cwd=tmp, check=True)
    clean_env = dict(env)
    del clean_env["LUA_INIT"]
    oracle = subprocess.check_output([str(lua), "-e", 'print(require("valid") == true)'],
                                     cwd=cwd, env=clean_env, timeout=15)
    assert oracle.strip() == b"true"
    has_pe_tools = WINDOWS and any(
        (Path(root) / "LLVM/bin/llvm-readobj.exe").is_file()
        for root in (os.environ.get("ProgramFiles"), os.environ.get("ProgramW6432")) if root
    )
    if os.environ.get("RUNNER_OS") == "Windows" and os.environ.get("RUNNER_ARCH") == "X64":
        assert has_pe_tools, "Hosted Windows x64 image is missing LLVM's PE inspector"
    has_symbols = (sys.platform == "darwin" or has_pe_tools
                   or (sys.platform == "linux" and Path("/usr/bin/readelf").is_file()))
    print("Native symbols:", "checked" if has_symbols else "unavailable; conservative result")
    healthy = scan("valid", 0 if has_symbols else 3)
    assert healthy["selected"]["stage"] == "c"
    native = subprocess.run([*command, "--native-dependencies", "valid"], cwd=cwd,
                            env=env, capture_output=True, timeout=20)
    expected_graph = sys.platform != "linux" or has_symbols
    assert native.returncode == (0 if expected_graph else 3), (native.stdout, native.stderr)
    graph = json.loads(native.stdout)
    assert graph["kind"] == "native-dependencies" and graph["model"] == "static-candidates"
    if expected_graph:
        assert graph["objects"][0]["state"] == "inspected"
        assert graph["objects"][0]["format"] == {"linux": "ELF", "darwin": "Mach-O",
                                                  "win32": "PE"}[sys.platform]
    if expected_graph:
        fixture_spec = importlib.util.spec_from_file_location("require_lens_native_fixture",
            ROOT / "tests/native/test_host_chain.py")
        fixture = importlib.util.module_from_spec(fixture_spec)
        fixture_spec.loader.exec_module(fixture)
        fixture.run(lua, launcher, tmp / "native provider chain")
    if has_symbols:
        assert any(f["code"] == "C_FILE" and "luaopen_valid" in f["evidence"]
                   for f in healthy["findings"])
        shutil.copyfile(module, cwd / "other.dll")
        assert any(f["code"] == "ENTRY_UNCONFIRMED" for f in scan("other", 3)["findings"])
    if sys.platform == "darwin":
        alternate_arch = "arm64" if os.uname().machine == "x86_64" else "x86_64"
        secondary = tmp / "alternate"
        subprocess.run(["cc", "-arch", alternate_arch, "-bundle", str(source),
                        "-o", str(secondary)], check=True)
        universal = cwd / "universal.dll"
        subprocess.run(["/usr/bin/lipo", "-create", str(module), str(secondary),
                        "-output", str(universal)], check=True)
        shutil.copyfile(universal, module)
        assert scan("valid", 0)["selected"]["stage"] == "c"
    if has_symbols:
        runtime_version = subprocess.check_output(
            [str(lua), "-e", "print(_VERSION)"], env=clean_env, cwd=cwd, text=True
        ).strip()
        imported = "lua_newuserdata" if runtime_version in ("Lua 5.4", "Lua 5.5") \
            else "lua_newuserdatauv"
        source.write_text(
            "#ifdef _WIN32\n__declspec(dllimport)\n#endif\nextern void " + imported + "(void);\n"
            "#ifdef _WIN32\n__declspec(dllexport)\n#endif\n"
            "int luaopen_abi(void *state) { (void)state; " + imported + "(); return 0; }\n"
        )
        abi = cwd / "abi.dll"
        if WINDOWS:
            provider = tmp / "provider.c"
            provider.write_text("__declspec(dllexport) void " + imported + "(void) {}\n")
            library = tmp / "provider.lib"
            subprocess.run(["cl.exe", "/nologo", "/LD", str(provider), "/link",
                            "/OUT:" + str(tmp / "provider.dll"), "/IMPLIB:" + str(library)],
                           cwd=tmp, check=True)
            compiler = ["cl.exe", "/nologo", "/LD", str(source), str(library), "/link",
                        "/OUT:" + str(abi)]
        elif sys.platform == "linux":
            compiler = ["cc", "-shared", "-fPIC", str(source), "-o", str(abi)]
        else:
            compiler = ["cc", "-bundle", "-undefined", "dynamic_lookup", str(source),
                        "-o", str(abi)]
        subprocess.run(compiler, cwd=tmp, check=True)
        assert any(f["code"] == "ABI_IMPORT_HINT" and imported in f["evidence"]
                   for f in scan("abi", 3)["findings"])
    if not WINDOWS:
        os.mkfifo(cwd / "fifo.dll")
        assert scan("fifo", 3)["selected"] is None
    print("Portable archive passed require, snapshot comparison, source, bytecode, and native checks.")


def pack(output, bundle=None):
    version = (ROOT / "VERSION").read_text().strip()
    name = f"require-lens-{version}"
    output.mkdir(parents=True, exist_ok=True)
    archive = output / f"{name}-portable.zip"
    files = public_files(ROOT, bundle)
    with zipfile.ZipFile(archive, "w") as out:
        for filename, path in sorted(files.items()):
            entry = zipfile.ZipInfo(f"{name}/{filename}")
            entry.create_system = 3
            entry.external_attr = (0o100755 if filename.endswith(".sh") else 0o100644) << 16
            out.writestr(entry, path.read_bytes(),
                         compress_type=zipfile.ZIP_DEFLATED)
    return archive


def build_bundle(lua, target):
    clean_env = {key: value for key, value in os.environ.items()
                 if not key.upper().startswith("LUA_INIT")}
    version = subprocess.check_output([str(lua), "-e", "print(_VERSION)"],
                                      cwd=ROOT, env=clean_env, text=True).strip()
    command = [str(lua)]
    if version != "Lua 5.1":
        command.append("-E")
    command.extend(["tools/bundle.lua", "src", str(target),
                    (ROOT / "VERSION").read_text().strip()])
    subprocess.run(command, cwd=ROOT, env=clean_env, check=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=(
        "pack", "pack-ci", "5.1.5", "5.2.4", "5.3.6", "5.4.8", "5.5.1"
    ))
    parser.add_argument("lua", nargs="?", type=Path)
    parser.add_argument("--archive-dir", type=Path)
    parser.add_argument("--performance-output", help="write portable source-lookup timings to JSON")
    parser.add_argument("--output-dir", type=Path, default=Path("dist"))
    args = parser.parse_args()
    if args.operation == "pack":
        print(pack(args.output_dir))
        return
    with tempfile.TemporaryDirectory(prefix="require-lens ci ") as directory:
        tmp = Path(directory)
        if args.operation == "pack-ci":
            bundle = tmp / "require-lens.lua"
            build_bundle(build_lua("5.3.6", tmp), bundle)
            print(pack(args.output_dir, bundle))
            return
        lua = args.lua.resolve() if args.lua else build_lua(args.operation, tmp)
        if args.archive_dir:
            archive, = args.archive_dir.glob("require-lens-*-portable.zip")
        else:
            bundle = tmp / "require-lens.lua"
            build_bundle(lua, bundle)
            archive = pack(tmp, bundle)
        with zipfile.ZipFile(archive) as zipped:
            zipped.extractall(tmp / "extracted")
        extracted, = (tmp / "extracted").iterdir()
        smoke(lua, extracted, tmp)
        if args.performance_output:
            from benchmark_portable import measure_portable
            measure_portable(lua, extracted, tmp / "bench", Path(args.performance_output))


if __name__ == "__main__":
    main()
