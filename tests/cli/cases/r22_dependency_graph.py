from pathlib import Path

from rl_harness import direct_bundle, lens, lua_bin, oracle, parse_json_report


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    tree = tmp / "private project"
    second = tmp / "second tree"
    tree.mkdir()
    second.mkdir()
    empty = tmp / "empty"
    empty.mkdir()
    marker = tmp / "source-executed"
    (tree / "entry.lua").write_text(
        "-- require('commented')\n"
        "local present = require('present')\n"
        "if false then require('optional') end\n"
        "require('entry')\n"
        "require('present')\n"
        "local dynamic = require(name)\n"
        "local f = assert(io.open(os.getenv('RL_GRAPH_MARKER'), 'w'))\n"
        "f:close()\n"
        "return true\n",
        encoding="utf-8",
    )
    (tree / "present.lua").write_text(
        "require('transitive')\n"
        "local f = assert(io.open(os.getenv('RL_GRAPH_MARKER'), 'w'))\n"
        "f:close()\n"
        "return 'first'\n",
        encoding="utf-8",
    )
    (tree / "transitive.lua").write_text("return true\n", encoding="utf-8")
    (second / "present.lua").write_text("return 'second'\n", encoding="utf-8")

    extra = ["--dependency-graph"]
    proc = lens(
        version,
        "entry",
        lua_path=";".join((str(tree / "?.lua"), str(second / "?.lua"))),
        cpath=str(empty / "?.so"),
        cwd=tmp,
        env_extra={"RL_GRAPH_MARKER": str(marker)},
        extra_args=extra,
    )
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    report = parse_json_report(proc)
    assert report["schema_version"] == 3
    graph = report["dependency_graph"]
    assert graph["complete"] is False
    assert graph["truncated"] is False
    assert [(item["module"], item["status"]) for item in graph["nodes"]] == [
        ("entry", "candidate"),
        ("present", "candidate"),
        ("optional", "missing"),
    ]
    assert Path(graph["nodes"][1]["selected"]["path"]) == tree / "present.lua"
    assert [(item["module"], item["relation"]) for item in graph["edges"]] == [
        ("present", "new"),
        ("optional", "new"),
        ("entry", "cycle"),
        ("present", "shared"),
    ]
    assert report["source_analysis"]["dynamic_calls"] == 1
    assert all(item["module"] != "transitive" for item in graph["nodes"])
    assert not marker.exists(), "graph inspection executed source"
    subcases.append({"id": "R22.graph", "status": "pass",
                     "detail": "direct literal calls resolve in precedence order without execution"})

    loaded = lens(
        version, "math", lua_path=str(empty / "?.lua"), cpath=str(empty / "?.so"),
        cwd=tmp, extra_args=["--dependency-graph"],
    )
    assert loaded.returncode == 0, loaded.stderr.decode("utf-8", "replace")
    loaded_report = parse_json_report(loaded)
    assert loaded_report["dependency_graph"]["nodes"] == [{
        "id": 1, "module": "math", "depth": 0, "status": "loaded",
        "selected": {"stage": "loaded"},
    }]
    subcases.append({"id": "R22.loaded", "status": "pass",
                     "detail": "loaded state is retained as the root graph result"})

    preload_marker = tmp / "preload-executed"
    preload_code = (
        "package.preload['graph_preloaded'] = function() "
        f"local h = assert(io.open({str(preload_marker)!r}, 'w')); h:close(); "
        "return {} end"
    )
    preloaded = direct_bundle(
        version, preload_code, "--lua", str(lua_bin(version)), "--format", "json",
        "--dependency-graph", "graph_preloaded", cwd=tmp,
        env_extra={"LUA_PATH": str(empty / "?.lua"), "LUA_CPATH": str(empty / "?.so")},
    )
    assert preloaded.returncode == 0, preloaded.stderr.decode("utf-8", "replace")
    preloaded_report = parse_json_report(preloaded)
    assert preloaded_report["dependency_graph"]["nodes"][0]["status"] == "preloaded"
    assert preloaded_report["selected"] == {"stage": "preload"}
    assert not preload_marker.exists(), "graph inspection invoked a preload loader"
    subcases.append({"id": "R22.preloaded", "status": "pass",
                     "detail": "preload state is retained without invoking the loader"})

    text = lens(
        version,
        "entry",
        lua_path=str(tree / "?.lua"),
        cpath=str(empty / "?.so"),
        cwd=tmp,
        fmt="text",
        extra_args=extra,
    )
    assert text.returncode == 0, text.stderr.decode("utf-8", "replace")
    text_output = text.stdout.decode("utf-8", "replace")
    assert "Direct dependency graph (incomplete)" in text_output
    assert "require('optional')" in text_output
    assert "require('transitive')" not in text_output
    subcases.append({"id": "R22.text", "status": "pass",
                     "detail": "text output states the graph's direct and incomplete scope"})

    redacted = lens(
        version,
        "entry",
        lua_path=str(tree / "?.lua"),
        cpath=str(empty / "?.so"),
        cwd=tmp,
        env_extra={"HOME": str(tmp / "private home"), "PWD": str(tmp)},
        extra_args=["--dependency-graph", "--redact"],
    )
    assert redacted.returncode == 0, redacted.stderr.decode("utf-8", "replace")
    redacted_report = parse_json_report(redacted)
    assert redacted_report["redacted"] is True
    output = redacted.stdout.decode("utf-8", "replace")
    assert redacted_report["module"].startswith("__rl_redacted_module_")
    redacted_graph = redacted_report["dependency_graph"]
    assert redacted_graph["nodes"][0]["module"] == redacted_report["module"]
    assert all(item["module"].startswith("__rl_redacted_module_")
               for item in redacted_graph["nodes"])
    assert all(item["module"].startswith("__rl_redacted_module_")
               for item in redacted_graph["edges"])
    assert str(tmp) not in output
    assert "path_hex" not in output
    assert redacted_report["dependency_graph"]["nodes"][1]["selected"]["path"].startswith(
        "<project-path-"
    )
    subcases.append({"id": "R22.redact", "status": "pass",
                     "detail": "graph paths and module names are redacted consistently"})

    invalid = tmp / "invalid"
    invalid.mkdir()
    (invalid / "broken.lua").write_text("local = 1\n", encoding="utf-8")
    unavailable = lens(
        version, "broken", lua_path=str(invalid / "?.lua"),
        cpath=str(empty / "?.so"), cwd=tmp, extra_args=extra,
    )
    assert unavailable.returncode == 1
    unavailable_report = parse_json_report(unavailable)
    assert unavailable_report["schema_version"] == 3
    assert unavailable_report["source_analysis"]["status"] == "unavailable"
    assert unavailable_report["dependency_graph"]["edges"] == []
    subcases.append({"id": "R22.invalid", "status": "pass",
                     "detail": "syntax-rejected source yields an empty incomplete graph"})

    assert not marker.exists(), "a static graph operation executed a candidate module"
    actual = oracle(
        version,
        "assert(require('present') == 'first')",
        cwd=tmp,
        env_extra={
            "LUA_PATH": ";".join((str(tree / "?.lua"), str(second / "?.lua"))),
            "LUA_CPATH": str(empty / "?.so"),
            "RL_GRAPH_MARKER": str(marker),
        },
    )
    assert actual.returncode == 0, actual.stderr.decode("utf-8", "replace")
    assert marker.is_file(), "runtime oracle did not execute the chosen source fixture"
    subcases.append({"id": "R22.oracle", "status": "pass",
                     "detail": "independent runtime require confirms the first path candidate"})
