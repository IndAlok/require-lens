from __future__ import annotations

from pathlib import Path

from rl_harness import lens, oracle, parse_json_report


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    tree = tmp / "source tree"
    tree.mkdir()
    empty = tmp / "empty"
    empty.mkdir()
    marker = tmp / "module-executed"

    (tree / "entry.lua").write_text(
        'local first = require("dep.one")\n'
        'local missing = require("absent.mod")\n'
        'local f = assert(io.open(os.getenv("RL_GRAPH_MARKER"), "w")); f:close()\n'
        'return first, missing\n', encoding="utf-8")
    (tree / "dep").mkdir()
    (tree / "dep/one.lua").write_text(
        'local nested = require("dep.two")\n'
        'local shared = require("shared")\n'
        'return nested, shared\n', encoding="utf-8")
    (tree / "dep/two.lua").write_text(
        'local cycle = require("dep.one")\nreturn cycle\n', encoding="utf-8")
    (tree / "shared.lua").write_text("return true\n", encoding="utf-8")

    lua_path = ";".join((str(tree / "?.lua"), str(tree / "?/init.lua")))
    args = ["--dependency-graph-depth", "3"]
    proc = lens(
        version, "entry", lua_path=lua_path, cpath=str(empty / "?.so"),
        cwd=tmp, env_extra={"RL_GRAPH_MARKER": str(marker)}, extra_args=args,
    )
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    report = parse_json_report(proc)
    assert report["schema_version"] == 4
    graph = report["dependency_graph"]
    assert graph["depth"] == 3 and graph["complete"] is False
    assert graph["truncated"] is False
    assert graph["source_scans"] == 3
    assert [node["module"] for node in graph["nodes"]] == [
        "entry", "dep.one", "absent.mod", "dep.two", "shared"
    ]
    assert [node["depth"] for node in graph["nodes"]] == [0, 1, 1, 2, 2]
    assert [node["scan_status"] for node in graph["nodes"]] == [
        "partial", "partial", "not-applicable", "partial", "partial"
    ]
    assert [edge["relation"] for edge in graph["edges"]] == [
        "new", "new", "new", "new", "cycle"
    ]
    assert graph["edges"][-1]["from"] == 4
    assert graph["edges"][-1]["to"] == 2
    assert not marker.exists(), "recursive static graph executed module code"
    text_proc = lens(
        version, "entry", lua_path=lua_path, cpath=str(empty / "?.so"),
        cwd=tmp, env_extra={"RL_GRAPH_MARKER": str(marker)}, fmt="text",
        extra_args=args,
    )
    assert text_proc.returncode == 0
    text = text_proc.stdout.decode("utf-8", "replace")
    assert "Recursive dependency graph (incomplete, depth 3)" in text
    assert "Child Lua sources scanned: 3" in text
    assert not marker.exists(), "recursive text report executed module code"
    subcases.append({"id": "R23.recursive", "status": "pass",
                     "detail": "recursive source evidence, stable ordering, and cycle detection"})

    redacted = lens(
        version, "entry", lua_path=lua_path, cpath=str(empty / "?.so"), cwd=tmp,
        env_extra={"RL_GRAPH_MARKER": str(marker)},
        extra_args=[*args, "--redact"],
    )
    assert redacted.returncode == 0, redacted.stderr.decode("utf-8", "replace")
    redacted_report = parse_json_report(redacted)
    encoded = redacted.stdout.decode("utf-8", "replace")
    assert redacted_report["redacted"] is True
    assert all(name not in encoded for name in ("entry", "dep.one", "dep.two", "shared"))
    assert str(tree) not in encoded and "path_hex" not in encoded
    assert not marker.exists()
    subcases.append({"id": "R23.redact", "status": "pass",
                     "detail": "recursive node names and source paths are redacted"})

    (tree / "oracle_root.lua").write_text(
        'local value = require("oracle.mid")\nreturn "root:" .. value\n',
        encoding="utf-8")
    (tree / "oracle").mkdir()
    (tree / "oracle/mid.lua").write_text(
        'local leaf = require("oracle.leaf")\nreturn "mid:" .. leaf\n',
        encoding="utf-8")
    (tree / "oracle/leaf.lua").write_text('return "leaf"\n', encoding="utf-8")
    oracle_report = lens(
        version, "oracle_root", lua_path=lua_path, cpath=str(empty / "?.so"), cwd=tmp,
        extra_args=["--dependency-graph-depth", "3"],
    )
    assert oracle_report.returncode == 0
    oracle_graph = parse_json_report(oracle_report)["dependency_graph"]
    assert [node["module"] for node in oracle_graph["nodes"]] == [
        "oracle_root", "oracle.mid", "oracle.leaf"]
    assert [edge["relation"] for edge in oracle_graph["edges"]] == ["new", "new"]
    actual = oracle(
        version, "assert(require('oracle_root') == 'root:mid:leaf')", cwd=tmp,
        env_extra={"LUA_PATH": lua_path, "LUA_CPATH": str(empty / "?.so")},
    )
    assert actual.returncode == 0, actual.stderr.decode("utf-8", "replace")
    subcases.append({"id": "R23.oracle", "status": "pass",
                     "detail": "independent require oracle confirms the recursive candidate chain"})

    for name, dependencies in {"cross": ["left", "right"], "left": ["right"],
                               "right": ["left"]}.items():
        (tree / (name + ".lua")).write_text(
            "".join(f'require("{dep}")\n' for dep in dependencies), encoding="utf-8")
    cross = lens(version, "cross", lua_path=lua_path, cpath=str(empty / "?.so"),
                 cwd=tmp, extra_args=args)
    assert cross.returncode == 0, cross.stderr
    edges = parse_json_report(cross)["dependency_graph"]["edges"]
    assert [(edge["from"], edge["to"], edge["relation"]) for edge in edges] == [
        (1, 2, "new"), (1, 3, "new"), (2, 3, "shared"), (3, 2, "cycle")]
    subcases.append({"id": "R23.cross-cycle", "status": "pass",
                     "detail": "a back-edge between independently discovered branches closes a cycle"})

    budget_root = tree / "budget.lua"
    budget_names = [f"budget.m{index:02d}" for index in range(1, 10)]
    budget_root.write_text("\n".join(
        'require("%s")' % name for name in budget_names
    ) + "\nreturn true\n", encoding="utf-8")
    (tree / "budget").mkdir()
    for name in budget_names:
        (tree / (name.replace(".", "/") + ".lua")).write_text(
            "return true\n", encoding="utf-8")
    limited = lens(
        version, "budget", lua_path=lua_path, cpath=str(empty / "?.so"),
        cwd=tmp, extra_args=["--dependency-graph-depth", "2"],
    )
    assert limited.returncode == 0, limited.stderr.decode("utf-8", "replace")
    limited_graph = parse_json_report(limited)["dependency_graph"]
    assert limited_graph["source_scans"] == 8
    assert limited_graph["truncated"] is True
    assert limited_graph["nodes"][-1]["scan_status"] == "limit"
    subcases.append({"id": "R23.budget", "status": "pass",
                     "detail": "child-source scan budget is explicit and enforced"})

    for depth in ("0", "4", "02", "2.0"):
        invalid = lens(
            version, "entry", lua_path=lua_path, cpath=str(empty / "?.so"),
            cwd=tmp, extra_args=["--dependency-graph-depth", depth],
        )
        assert invalid.returncode == 2
    subcases.append({"id": "R23.depth", "status": "pass",
                     "detail": "invalid recursive depth values are rejected"})

    depth_one = lens(
        version, "entry", lua_path=lua_path, cpath=str(empty / "?.so"), cwd=tmp,
        extra_args=["--dependency-graph-depth=1"],
    )
    assert depth_one.returncode == 0
    graph_one = parse_json_report(depth_one)["dependency_graph"]
    assert graph_one["depth"] == 1 and graph_one["source_scans"] == 0
    assert graph_one["nodes"][1]["scan_status"] == "depth-limit"
    subcases.append({"id": "R23.depth-bound", "status": "pass",
                     "detail": "depth one stops before scanning child sources"})

    loaded = lens(
        version, "math", lua_path=lua_path, cpath=str(empty / "?.so"), cwd=tmp,
        extra_args=["--dependency-graph-depth", "1"],
    )
    assert loaded.returncode == 0
    loaded_report = parse_json_report(loaded)
    loaded_graph = loaded_report["dependency_graph"]
    assert loaded_report["selected"] == {"stage": "loaded"}
    assert loaded_graph["nodes"][0]["status"] == "loaded"
    assert loaded_graph["nodes"][0]["scan_status"] == "not-applicable"
    assert loaded_graph["source_scans"] == 0 and loaded_graph["edges"] == []
    subcases.append({"id": "R23.loaded", "status": "pass",
                     "detail": "already-loaded root is preserved without a source scan"})

    (tree / "invalid_root.lua").write_text("local = invalid Lua\n", encoding="utf-8")
    invalid_root = lens(
        version, "invalid_root", lua_path=lua_path, cpath=str(empty / "?.so"), cwd=tmp,
        extra_args=["--dependency-graph-depth", "2"],
    )
    assert invalid_root.returncode == 1
    invalid_report = parse_json_report(invalid_root)
    invalid_graph = invalid_report["dependency_graph"]
    assert invalid_report["outcome"] == "blocked"
    assert len(invalid_graph["nodes"]) == 1 and invalid_graph["edges"] == []
    assert invalid_graph["nodes"][0]["scan_status"] == "unavailable"
    subcases.append({"id": "R23.invalid-root-source", "status": "pass",
                     "detail": "syntax-invalid root is blocked and yields no guessed edges"})

    (tree / "bad_root.lua").write_text('require("bad_child")\nreturn true\n', encoding="utf-8")
    (tree / "bad_child.lua").write_text("local = invalid Lua\n", encoding="utf-8")
    bad_child = lens(
        version, "bad_root", lua_path=lua_path, cpath=str(empty / "?.so"), cwd=tmp,
        extra_args=["--dependency-graph-depth", "2"],
    )
    assert bad_child.returncode == 0, bad_child.stderr.decode("utf-8", "replace")
    bad_graph = parse_json_report(bad_child)["dependency_graph"]
    assert bad_graph["nodes"][1]["status"] == "candidate"
    assert bad_graph["nodes"][1]["scan_status"] == "unavailable"
    assert bad_graph["truncated"] is False
    subcases.append({"id": "R23.bad-child-source", "status": "pass",
                     "detail": "invalid child source remains selected with unavailable scan evidence"})

    edge_root = tree / "edge_root.lua"
    branches = [f"edge.branch{index}" for index in range(1, 8)]
    edge_root.write_text("\n".join(f'require("{name}")' for name in branches)
                         + "\nreturn true\n", encoding="utf-8")
    edge_dir = tree / "edge"
    edge_dir.mkdir()
    for index in range(1, 8):
        (edge_dir / f"branch{index}.lua").write_text(
            '\n'.join('require("edge.shared")' for _ in range(10)) + "\n",
            encoding="utf-8")
    (edge_dir / "shared.lua").write_text("return true\n", encoding="utf-8")
    edge_limited = lens(
        version, "edge_root", lua_path=lua_path, cpath=str(empty / "?.so"), cwd=tmp,
        extra_args=["--dependency-graph-depth", "3"],
    )
    assert edge_limited.returncode == 0, edge_limited.stderr.decode("utf-8", "replace")
    edge_graph = parse_json_report(edge_limited)["dependency_graph"]
    assert len(edge_graph["edges"]) == edge_graph["limits"]["edges"] == 64
    assert edge_graph["truncated"] is True
    assert len(edge_graph["nodes"]) < edge_graph["limits"]["nodes"]
    subcases.append({"id": "R23.edge-limit", "status": "pass",
                     "detail": "global edge budget stops traversal before node budget"})

    node_root = tree / "node_root.lua"
    node_names = [f"node_budget.m{index:02d}" for index in range(1, 17)]
    leaf_names = [f"node_leaf.m{index:02d}" for index in range(1, 17)]
    node_root.write_text("\n".join(f'require("{name}")' for name in node_names)
                         + "\nreturn true\n", encoding="utf-8")
    node_dir = tree / "node_budget"
    node_dir.mkdir()
    for name in node_names:
        (tree / (name.replace(".", "/") + ".lua")).write_text(
            "\n".join(f'require("{leaf}")' for leaf in leaf_names) + "\n",
            encoding="utf-8")
    leaf_dir = tree / "node_leaf"
    leaf_dir.mkdir()
    for name in leaf_names:
        (tree / (name.replace(".", "/") + ".lua")).write_text(
            "return true\n", encoding="utf-8")
    node_limited = lens(
        version, "node_root", lua_path=lua_path, cpath=str(empty / "?.so"), cwd=tmp,
        extra_args=["--dependency-graph-depth", "2"],
    )
    assert node_limited.returncode == 0, node_limited.stderr.decode("utf-8", "replace")
    node_graph = parse_json_report(node_limited)["dependency_graph"]
    assert len(node_graph["nodes"]) == node_graph["limits"]["nodes"] == 32
    assert node_graph["truncated"] is True
    assert any(edge["relation"] == "node_limit" for edge in node_graph["edges"])
    subcases.append({"id": "R23.node-limit", "status": "pass",
                     "detail": "node budget preserves unresolved dependency edges explicitly"})
