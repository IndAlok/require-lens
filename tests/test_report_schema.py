"""Validate real static reports and schema rejection behavior."""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

from jsonschema import Draft202012Validator


REPO = Path(__file__).resolve().parents[1]
SCHEMA_V1 = REPO / "docs" / "schemas" / "require-lens-report-v1.schema.json"
SCHEMA_V2 = REPO / "docs" / "schemas" / "require-lens-report-v2.schema.json"
SCHEMA_V3 = REPO / "docs" / "schemas" / "require-lens-report-v3.schema.json"
SCHEMA_V4 = REPO / "docs" / "schemas" / "require-lens-report-v4.schema.json"
SNAPSHOT_SCHEMA = REPO / "docs" / "schemas" / "require-lens-snapshot-v1.schema.json"
SNAPSHOT_SCHEMA_V2 = REPO / "docs" / "schemas" / "require-lens-snapshot-v2.schema.json"
COMPARISON_SCHEMA = REPO / "docs" / "schemas" / "require-lens-snapshot-comparison-v1.schema.json"
LAUNCHERS = (REPO / "bin" / "require-lens", REPO / "bin" / "require-lens.py")


def run_report(launcher: Path, lua: Path, module: str, cwd: Path,
               lua_path: str, cpath: str, redact: bool = False,
               source_dependencies: bool = False, dependency_graph: bool = False,
               dependency_graph_depth: int | None = None, native_dependencies: bool = False):
    command = [str(launcher), "--lua", str(lua), "--format", "json"]
    if launcher.suffix == ".py":
        command.insert(0, sys.executable)
    if redact:
        command.append("--redact")
    if native_dependencies:
        command.append("--native-dependencies")
    if source_dependencies:
        command.append("--source-dependencies")
    if dependency_graph:
        command.append("--dependency-graph")
    if dependency_graph_depth is not None:
        command.extend(["--dependency-graph-depth", str(dependency_graph_depth)])
    command.append(module)
    env = {
        "LC_ALL": "C",
        "PATH": "/usr/bin:/bin",
        "HOME": str(cwd / "synthetic-home"),
        "PWD": str(cwd),
        "LUA_PATH": lua_path,
        "LUA_CPATH": cpath,
    }
    process = subprocess.run(
        command,
        cwd=str(cwd),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=20,
        check=False,
    )
    if process.stderr:
        raise AssertionError(process.stderr.decode("utf-8", "replace"))
    try:
        report = json.loads(process.stdout)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise AssertionError("launcher did not emit valid UTF-8 JSON") from error
    return process.returncode, report, process.stdout


def validate(validator: Draft202012Validator, report: dict, label: str) -> None:
    errors = sorted(validator.iter_errors(report), key=lambda error: list(error.path))
    if errors:
        details = "; ".join(
            "%s: %s" % ("/".join(map(str, error.path)) or "$", error.message)
            for error in errors
        )
        raise AssertionError("%s violates report schema: %s" % (label, details))


def check_module_inspection(lua: Path, cwd: Path) -> int:
    schema = json.loads((SCHEMA_V1.parent / "require-lens-module-inspection-v1.schema.json")
                        .read_text(encoding="utf-8"))
    Draft202012Validator.check_schema(schema)
    validator = Draft202012Validator(schema)
    script = cwd / "inspect.lua"
    script.write_text(
        'local rl = dofile(arg[1])\n'
        'local name = "schema.inspection"\n'
        'package.loaded[name] = false\n'
        'local default = assert(rl.inspect(name))\n'
        'local observed = assert(rl.inspect(name, { include_registry = true }))\n'
        'debug = nil\n'
        'local no_debug = dofile(arg[1])\n'
        'local unavailable = assert(no_debug.inspect(name, { include_registry = true }))\n'
        'print(assert(rl.encode_json(rl.array({ default, observed, unavailable }))))\n',
        encoding="utf-8",
    )
    process = subprocess.run([lua, script, REPO / "src/diagnostics.lua"], cwd=cwd,
                             env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
                             capture_output=True, check=True, timeout=15)
    reports = json.loads(process.stdout)
    assert [report["registry"]["status"] for report in reports] == [
        "not-requested", "observed", "unavailable"]
    for report in reports:
        validate(validator, report, "single-module inspection")
    observed = reports[1]
    assert not validator.is_valid(dict(observed, unsupported=True))
    broken = dict(observed, preload={"table_type": "table", "value_type": "nil",
                                    "present": True, "truthy": True})
    assert not validator.is_valid(broken)
    return 5


def run_snapshot(lua: Path, cwd: Path) -> dict:
    script = cwd / "emit_snapshot.lua"
    script.write_text(
        'local rl = dofile(arg[1])\n'
        'local null = assert(rl.decode_json("null"))\n'
        'assert(rl.register_adapter({api_version=1,id="schema-null",'
        'label="Schema null fixture",semantics={nullable=null},'
        'identify=function() error("snapshot invoked adapter") end}))\n'
        'io.write(assert(rl.snapshot_json()))\n',
        encoding="utf-8",
    )
    command = [str(lua), str(script), str(REPO / "src" / "diagnostics.lua")]
    process = subprocess.run(
        command,
        cwd=str(cwd),
        env={"LC_ALL": "C", "PATH": "/usr/bin:/bin", "HOME": str(cwd)},
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=20,
        check=False,
    )
    if process.returncode != 0:
        raise AssertionError("snapshot exporter failed: "
                             + process.stderr.decode("utf-8", "replace"))
    try:
        return json.loads(process.stdout)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise AssertionError("snapshot exporter did not emit valid UTF-8 JSON") from error


def run_context_snapshot(lua: Path, cwd: Path) -> dict:
    script = cwd / "emit_context_snapshot.lua"
    script.write_text(
        'local rl = dofile(arg[1])\n'
        'local env = { LUA_PATH = false, LUA_CPATH = false }\n'
        'for minor = 1, 5 do env["LUA_PATH_5_"..minor] = false; '
        'env["LUA_CPATH_5_"..minor] = false end\n'
        'env.LUA_PATH_5_4 = "/private/project/?.lua"\n'
        'local context = { cwd = "/private/project", environment = env }\n'
        'local snapshot = assert(rl.snapshot_context(context))\n'
        'local exported = assert(rl.snapshot_context_json(context))\n'
        'assert(assert(rl.decode_snapshot(exported)).schema_version == 2)\n'
        'local redacted = assert(rl.redact_snapshot(snapshot, '
        '{ path_prefixes = { "/private" } }))\n'
        'io.write(assert(rl.encode_json({ snapshot = snapshot, redacted = redacted })))\n',
        encoding="utf-8")
    process = subprocess.run(
        [str(lua), str(script), str(REPO / "src" / "diagnostics.lua")],
        cwd=str(cwd), env={"LC_ALL": "C", "PATH": "/usr/bin:/bin", "HOME": str(cwd)},
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=20, check=False,
    )
    if process.returncode != 0:
        raise AssertionError("context snapshot exporter failed: "
                             + process.stderr.decode("utf-8", "replace"))
    try:
        return json.loads(process.stdout)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise AssertionError("context snapshot exporter did not emit valid JSON") from error


def run_snapshot_comparison(launcher: Path, lua: Path, left: Path, right: Path,
                            cwd: Path, redact: bool = False):
    command = [str(launcher), "--lua", str(lua), "--format", "json",
               "--compare-snapshots", str(left), str(right)]
    if launcher.suffix == ".py":
        command.insert(0, sys.executable)
    if redact:
        command.append("--redact")
    process = subprocess.run(
        command, cwd=str(cwd), env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=20, check=False)
    if process.stderr:
        raise AssertionError(process.stderr.decode("utf-8", "replace"))
    try:
        report = json.loads(process.stdout)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise AssertionError("snapshot comparison did not emit valid UTF-8 JSON") from error
    return process.returncode, report, process.stdout


def check_snapshot_schema(validator: Draft202012Validator, snapshot: dict) -> None:
    validate(validator, snapshot, "cooperative snapshot")
    invalid = []
    wrong_version = json.loads(json.dumps(snapshot))
    wrong_version["schema_version"] = 2
    invalid.append(("unsupported snapshot version", wrong_version))
    unknown = json.loads(json.dumps(snapshot))
    unknown["unexpected"] = True
    invalid.append(("unknown snapshot field", unknown))
    malformed = json.loads(json.dumps(snapshot))
    malformed["package"]["loaded"].append(
        {"name": "broken", "value_type": "mystery", "truthy": True}
    )
    invalid.append(("unknown loaded value type", malformed))
    for label, document in invalid:
        if validator.is_valid(document):
            raise AssertionError("snapshot schema accepted %s" % label)


def check_context_snapshot_schema(validator: Draft202012Validator, snapshot: dict) -> int:
    validate(validator, snapshot, "cooperative context snapshot")
    invalid = []
    wrong_version = json.loads(json.dumps(snapshot))
    wrong_version["schema_version"] = 1
    invalid.append(("v1 context snapshot", wrong_version))
    missing_context_limit = json.loads(json.dumps(snapshot))
    missing_context_limit["limits"].pop("context_truncated")
    invalid.append(("missing context truncation state", missing_context_limit))
    unknown_variable = json.loads(json.dumps(snapshot))
    unknown_variable["context"]["environment"]["variables"][0]["name"] = "PATH"
    invalid.append(("non-Lua environment variable", unknown_variable))
    false_redaction = json.loads(json.dumps(snapshot))
    false_redaction["redacted"] = False
    invalid.append(("false redaction marker", false_redaction))
    for label, document in invalid:
        if validator.is_valid(document):
            raise AssertionError("context snapshot schema accepted %s" % label)
    return 5


def check_invalid_comparison_documents(validator: Draft202012Validator,
                                       report: dict) -> None:
    invalid = []
    wrong_operation = json.loads(json.dumps(report))
    wrong_operation["operation"] = "load"
    invalid.append(("wrong comparison operation", wrong_operation))
    included = json.loads(json.dumps(report))
    included["values_included"] = True
    invalid.append(("unredacted string values in CLI output", included))
    unknown = json.loads(json.dumps(report))
    unknown["unexpected"] = True
    invalid.append(("unknown comparison field", unknown))
    for label, document in invalid:
        if validator.is_valid(document):
            raise AssertionError("comparison schema accepted %s" % label)


def check_snapshot_comparisons(validator: Draft202012Validator,
                               launcher: Path, lua: Path, root: Path,
                               snapshot: dict, launcher_name: str) -> int:
    left = root / "snapshot-left.json"
    right = root / "snapshot-right.json"
    left.write_text(json.dumps(snapshot, ensure_ascii=False), encoding="utf-8")
    changed = json.loads(json.dumps(snapshot))
    changed["package"]["path"] = changed["package"].get("path", "") + ";private/?.lua"
    changed["package"]["loaded"].append(
        {"name": "schema_private_module", "value_type": "table", "truthy": True})
    right.write_text(json.dumps(changed, ensure_ascii=False), encoding="utf-8")

    status, report, output = run_snapshot_comparison(launcher, lua, left, right, root)
    if status != 1 or report.get("outcome") != "different":
        raise AssertionError("snapshot comparison via %s did not report differences" % launcher_name)
    validate(validator, report, "snapshot comparison via %s" % launcher_name)
    encoded = output.decode("utf-8")
    if "private/?.lua" in encoded or report.get("values_included") is not False:
        raise AssertionError("snapshot comparison exposed path values")
    check_invalid_comparison_documents(validator, report)

    status, redacted, redacted_output = run_snapshot_comparison(
        launcher, lua, left, right, root, redact=True)
    if status != 1 or redacted.get("redacted") is not True:
        raise AssertionError("redacted snapshot comparison via %s failed" % launcher_name)
    validate(validator, redacted, "redacted snapshot comparison via %s" % launcher_name)
    if b"schema_private_module" in redacted_output:
        raise AssertionError("redacted snapshot comparison retained a module name")
    return 2


def validate_graph_invariants(report: dict) -> None:
    graph = report["dependency_graph"]
    nodes = graph["nodes"]
    by_id = {node["id"]: node for node in nodes}
    if len(by_id) != len(nodes) or sorted(by_id) != list(range(1, len(nodes) + 1)):
        raise AssertionError("graph node identifiers are not unique and contiguous")
    if nodes[0]["id"] != 1 or nodes[0]["depth"] != 0:
        raise AssertionError("graph root node is malformed")
    if not report.get("redacted") and nodes[0]["module"] != report["module"]:
        raise AssertionError("graph root does not identify the requested module")
    for edge in graph["edges"]:
        target = edge["to"]
        if target is not None:
            if target not in by_id or by_id[target]["module"] != edge["module"]:
                raise AssertionError("graph edge does not match its target node")
            if by_id[target]["status"] != edge["status"]:
                raise AssertionError("graph edge status differs from its target")
        elif edge["relation"] not in ("node_limit", "inspection_error"):
            raise AssertionError("unexpanded graph edge has no limiting reason")


def check_invalid_documents(validator: Draft202012Validator, report: dict) -> None:
    invalid = []
    wrong_version = dict(report)
    wrong_version["schema_version"] = 2
    invalid.append(("unsupported schema version", wrong_version))

    wrong_state = json.loads(json.dumps(report))
    wrong_state["candidates"].append(
        {"stage": "lua", "path": "unused.lua", "state": "imaginary"}
    )
    invalid.append(("unknown candidate state", wrong_state))

    wrong_selected = json.loads(json.dumps(report))
    wrong_selected["selected"] = {"stage": "loaded", "path": "unexpected.lua"}
    invalid.append(("filesystem path on loaded selection", wrong_selected))

    leaked_redaction = json.loads(json.dumps(report))
    leaked_redaction["redacted"] = True
    leaked_redaction.setdefault("runtime", {})["executable_hex"] = "2f746d70"
    invalid.append(("reversible path bytes in redacted report", leaked_redaction))

    for label, document in invalid:
        if validator.is_valid(document):
            raise AssertionError("schema accepted %s" % label)


def check_invalid_v2_documents(validator: Draft202012Validator, report: dict) -> None:
    invalid = []
    wrong_version = json.loads(json.dumps(report))
    wrong_version["schema_version"] = 1
    invalid.append(("v1 version with v2 source field", wrong_version))
    exhaustive = json.loads(json.dumps(report))
    exhaustive["source_analysis"]["complete"] = True
    invalid.append(("claimed exhaustive lexical scan", exhaustive))
    malformed = json.loads(json.dumps(report))
    malformed["source_analysis"]["literal_requires"].append(
        {"module": "bad/name", "line": 1}
    )
    invalid.append(("invalid literal module name", malformed))
    for label, document in invalid:
        if validator.is_valid(document):
            raise AssertionError("v2 schema accepted %s" % label)


def check_invalid_v3_documents(validator: Draft202012Validator, report: dict) -> None:
    invalid = []
    wrong_version = json.loads(json.dumps(report))
    wrong_version["schema_version"] = 2
    invalid.append(("v2 version with graph field", wrong_version))
    exhaustive = json.loads(json.dumps(report))
    exhaustive["dependency_graph"]["complete"] = True
    invalid.append(("claimed complete static graph", exhaustive))
    bad_edge = json.loads(json.dumps(report))
    bad_edge["dependency_graph"]["edges"][0]["relation"] = "runtime-loaded"
    invalid.append(("unknown graph relation", bad_edge))
    leaked_path_bytes = json.loads(json.dumps(report))
    leaked_path_bytes["redacted"] = True
    leaked_path_bytes["dependency_graph"]["nodes"][1]["selected"]["path_hex"] = "2f746d70"
    invalid.append(("reversible graph path in redacted report", leaked_path_bytes))
    for label, document in invalid:
        if validator.is_valid(document):
            raise AssertionError("v3 schema accepted %s" % label)


def check_invalid_v4_documents(validator: Draft202012Validator, report: dict) -> None:
    invalid = []
    wrong_version = json.loads(json.dumps(report))
    wrong_version["schema_version"] = 3
    invalid.append(("v3 version with recursive graph fields", wrong_version))
    over_depth = json.loads(json.dumps(report))
    over_depth["dependency_graph"]["depth"] = 4
    invalid.append(("depth above the hard limit", over_depth))
    bad_scan = json.loads(json.dumps(report))
    bad_scan["dependency_graph"]["nodes"][0]["scan_status"] = "complete"
    invalid.append(("unknown source-scan state", bad_scan))
    for label, document in invalid:
        if validator.is_valid(document):
            raise AssertionError("v4 schema accepted %s" % label)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--lua", required=True, type=Path)
    args = parser.parse_args()
    args.lua = args.lua.resolve()
    if not args.lua.is_file():
        parser.error("Lua interpreter does not exist: %s" % args.lua)
    if not os.name == "posix":
        parser.error("report schema integration fixtures currently require POSIX paths")

    schema_v1 = json.loads(SCHEMA_V1.read_text(encoding="utf-8"))
    schema_v2 = json.loads(SCHEMA_V2.read_text(encoding="utf-8"))
    schema_v3 = json.loads(SCHEMA_V3.read_text(encoding="utf-8"))
    schema_v4 = json.loads(SCHEMA_V4.read_text(encoding="utf-8"))
    snapshot_schema = json.loads(SNAPSHOT_SCHEMA.read_text(encoding="utf-8"))
    snapshot_schema_v2 = json.loads(SNAPSHOT_SCHEMA_V2.read_text(encoding="utf-8"))
    comparison_schema = json.loads(COMPARISON_SCHEMA.read_text(encoding="utf-8"))
    Draft202012Validator.check_schema(schema_v1)
    Draft202012Validator.check_schema(schema_v2)
    Draft202012Validator.check_schema(schema_v3)
    Draft202012Validator.check_schema(schema_v4)
    Draft202012Validator.check_schema(snapshot_schema)
    Draft202012Validator.check_schema(snapshot_schema_v2)
    Draft202012Validator.check_schema(comparison_schema)
    validator = Draft202012Validator(schema_v1)
    validator_v2 = Draft202012Validator(schema_v2)
    validator_v3 = Draft202012Validator(schema_v3)
    validator_v4 = Draft202012Validator(schema_v4)
    native_schema = json.loads((SCHEMA_V1.parent / "require-lens-native-dependencies-v2.schema.json").read_text())
    Draft202012Validator.check_schema(native_schema)
    native_validator = Draft202012Validator(native_schema)
    snapshot_validator = Draft202012Validator(snapshot_schema)
    snapshot_validator_v2 = Draft202012Validator(snapshot_schema_v2)
    comparison_validator = Draft202012Validator(comparison_schema)
    passed = 0
    with tempfile.TemporaryDirectory(prefix="require-lens-schema-") as temp:
        root = Path(temp)
        module_dir = root / "private project"
        module_dir.mkdir()
        (module_dir / "schema_source.lua").write_text(
            'local dependency = require("schema_dep")\nreturn true\n', encoding="utf-8")
        (module_dir / "schema_dep.lua").write_text(
            'local dependency = require("schema_leaf")\nreturn true\n', encoding="utf-8")
        (module_dir / "schema_leaf.lua").write_text(
            'local dependency = require("schema_dep")\nreturn true\n', encoding="utf-8")
        empty = root / "empty"
        empty.mkdir()
        empty_lua = str(empty / "?.lua")
        empty_c = str(empty / "?.so")

        passed += check_module_inspection(args.lua, root)
        snapshot = run_snapshot(args.lua, root)
        check_snapshot_schema(snapshot_validator, snapshot)
        passed += 4
        context_payload = run_context_snapshot(args.lua, root)
        context_snapshot = context_payload["snapshot"]
        check_context_snapshot_schema(snapshot_validator_v2, context_snapshot)
        validate(snapshot_validator_v2, context_payload["redacted"],
                 "redacted cooperative context snapshot")
        if "/private" in json.dumps(context_payload["redacted"]):
            raise AssertionError("redacted context snapshot retained its path prefix")
        passed += 6

        subprocess.run(["cc", "-fPIC", "-shared", "-nostdlib", "-x", "c", "-", "-o",
                        str(module_dir / "nativeprobe.so")], input=b"int luaopen_nativeprobe(void *s) { return 0; }",
                       check=True)
        for launcher_index, launcher in enumerate(LAUNCHERS):
            for redact in (True, False):
                status, native, _ = run_report(launcher, args.lua, "nativeprobe", root,
                    empty_lua, str(module_dir / "?.so"), redact=redact, native_dependencies=True)
                assert status == 0 and native["objects"] and native["symbols"]
                validate(native_validator, native, "native dependency report")
                assert not native_validator.is_valid({**native, "provider_selected": True})
                if redact:
                    assert "nativeprobe" not in json.dumps(native)
                    assert not native_validator.is_valid({**native, "objects": [
                        {**native["objects"][0], "path": "/private/module"}]})
                passed += 1
            if not launcher.is_file():
                raise AssertionError("missing launcher: %s" % launcher)
            passed += check_snapshot_comparisons(
                comparison_validator, launcher, args.lua, root,
                snapshot, launcher.name)
            cases = [
                ("loaded module", "math", empty_lua, empty_c, False, 0),
                ("missing module", "schema_missing", empty_lua, empty_c, False, 1),
                ("source module", "schema_source", str(module_dir / "?.lua"), empty_c, False, 0),
                ("redacted source", "schema_source", str(module_dir / "?.lua"), empty_c, True, 0),
            ]
            for label, module, lua_path, cpath, redact, expected_status in cases:
                status, report, _ = run_report(
                    launcher, args.lua, module, root, lua_path, cpath, redact
                )
                if status != expected_status:
                    raise AssertionError("%s returned %s, expected %s" %
                                         (label, status, expected_status))
                validate(validator, report, "%s via %s" % (label, launcher.name))
                if redact and report.get("redacted") is not True:
                    raise AssertionError("redacted report marker is absent")
                passed += 1

            for label, redact in (("recursive dependency graph", False),
                                  ("redacted recursive dependency graph", True)):
                status, report, output = run_report(
                    launcher, args.lua, "schema_source", root,
                    str(module_dir / "?.lua"), empty_c, redact=redact,
                    dependency_graph_depth=3,
                )
                if status != 0:
                    raise AssertionError("%s returned %s" % (label, status))
                validate(validator_v4, report, "%s via %s" % (label, launcher.name))
                graph = report["dependency_graph"]
                if report["schema_version"] != 4 or graph["depth"] != 3:
                    raise AssertionError("recursive graph did not select schema v4")
                if graph["source_scans"] != 2 or graph["truncated"]:
                    raise AssertionError("recursive graph source-scan accounting is wrong")
                validate_graph_invariants(report)
                relations = [edge["relation"] for edge in graph["edges"]]
                if relations != ["new", "new", "cycle"]:
                    raise AssertionError("recursive graph did not identify the dependency cycle")
                if not redact:
                    if [node["module"] for node in graph["nodes"]] != [
                        "schema_source", "schema_dep", "schema_leaf"
                    ]:
                        raise AssertionError("recursive graph node order is not stable")
                    check_invalid_v4_documents(validator_v4, report)
                    passed += 4
                else:
                    encoded = output.decode("utf-8")
                    if any(name in encoded for name in ("schema_source", "schema_dep", "schema_leaf")):
                        raise AssertionError("redacted v4 report retained module identifiers")
                    if "path_hex" in encoded or str(module_dir) in encoded:
                        raise AssertionError("redacted v4 report retained source paths")
                passed += 1

            for label, module, lua_path, redact in (
                ("source dependency evidence", "schema_source",
                 str(module_dir / "?.lua"), False),
                ("redacted source dependency evidence", "schema_source",
                 str(module_dir / "?.lua"), True),
                ("loaded module without source", "math", empty_lua, False),
            ):
                status, report, _ = run_report(
                    launcher, args.lua, module, root, lua_path, empty_c,
                    redact=redact, source_dependencies=True,
                )
                if status != 0:
                    raise AssertionError("%s returned %s" % (label, status))
                validate(validator_v2, report, "%s via %s" % (label, launcher.name))
                if report["schema_version"] != 2:
                    raise AssertionError("source dependency option did not select schema v2")
                if module == "schema_source":
                    analysis = report["source_analysis"]
                    if analysis["status"] != "partial" or analysis["complete"]:
                        raise AssertionError("source analysis overstated its completeness")
                    if redact:
                        if "schema_dep" in json.dumps(report) or "schema_source" in json.dumps(report):
                            raise AssertionError("redacted v2 report retained module identifiers")
                        dependency = analysis["literal_requires"][0]["module"]
                        if dependency == report["module"] or not dependency.startswith("__rl_redacted_module_"):
                            raise AssertionError("v2 module placeholders are inconsistent")
                    elif analysis["literal_requires"] != [{"module": "schema_dep", "line": 1}]:
                        raise AssertionError("unexpected literal require evidence")
                elif report["source_analysis"]["status"] != "not_applicable":
                    raise AssertionError("loaded module incorrectly claims source analysis")
                if redact and report.get("redacted") is not True:
                    raise AssertionError("redacted v2 report marker is absent")
                if label == "source dependency evidence":
                    check_invalid_v2_documents(validator_v2, report)
                    passed += 3
                passed += 1

            for label, redact in (("dependency graph", False),
                                  ("redacted dependency graph", True)):
                status, report, output = run_report(
                    launcher, args.lua, "schema_source", root,
                    str(module_dir / "?.lua"), empty_c, redact=redact,
                    dependency_graph=True,
                )
                if status != 0:
                    raise AssertionError("%s returned %s" % (label, status))
                validate(validator_v3, report, "%s via %s" % (label, launcher.name))
                if report["schema_version"] != 3:
                    raise AssertionError("dependency graph did not select schema v3")
                graph = report["dependency_graph"]
                if graph["complete"] or graph["depth"] != 1:
                    raise AssertionError("graph overstated its scope")
                validate_graph_invariants(report)
                if not redact:
                    if [(node["module"], node["status"]) for node in graph["nodes"]] != [
                        ("schema_source", "candidate"), ("schema_dep", "candidate")
                    ]:
                        raise AssertionError("unexpected direct graph nodes")
                    check_invalid_v3_documents(validator_v3, report)
                    passed += 4
                else:
                    encoded = output.decode("utf-8")
                    if "schema_source" in encoded or "schema_dep" in encoded:
                        raise AssertionError("redacted v3 report retained module identifiers")
                    if "path_hex" in encoded or str(module_dir) in encoded:
                        raise AssertionError("redacted v3 report retained source paths")
                passed += 1

            raw_dir = (os.fsencode(root) + b"/private-\xff-directory-"
                       + str(launcher_index).encode())
            os.mkdir(raw_dir)
            raw_file = raw_dir + b"/schema_bytes.lua"
            with open(raw_file, "wb") as handle:
                handle.write(b"return true\n")
            raw_template = os.fsdecode(raw_dir) + "/?.lua"
            for redact in (False, True):
                status, report, output = run_report(
                    launcher, args.lua, "schema_bytes", root,
                    raw_template, empty_c, redact
                )
                if status != 0:
                    raise AssertionError("invalid-byte report returned %s" % status)
                validate(validator, report, "invalid-byte path via %s" % launcher.name)
                if redact:
                    if b"path_hex" in output or b"executable_hex" in output:
                        raise AssertionError("redacted report retained reversible path bytes")
                else:
                    candidate = next(
                        item for item in report["candidates"]
                        if item.get("state") == "selected"
                    )
                    if bytes.fromhex(candidate["path_hex"]) != raw_file:
                        raise AssertionError("path_hex does not preserve exact filesystem bytes")
                passed += 1

            status, report, _ = run_report(
                launcher, args.lua, "schema_missing", root, empty_lua, empty_c
            )
            if status != 1:
                raise AssertionError("negative schema fixture setup failed")
            check_invalid_documents(validator, report)
            passed += 4

    print("report schema: PASS (%d report and rejection checks)" % passed)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
