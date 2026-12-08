from pathlib import Path
from rl_harness import direct_bundle, findings, lens, lua_bin, parse_json_report


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    empty = tmp / "empty"
    empty.mkdir()
    proc = lens(version, "math", lua_path=str(empty / "?.lua"),
                cpath=str(empty / "?.so"), cwd=tmp)
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["outcome"] == "located"
    assert report["selected"] == {"stage": "loaded"}
    assert "ALREADY_LOADED" in findings(report)
    assert report["runtime"]["version"]
    subcases.append({"id": "R01.a", "status": "pass", "detail": "math ALREADY_LOADED"})

    marker = tmp / "preload-ran.marker"
    harness = f"""
package.loaded['demo_preload'] = false
package.preload['demo_preload'] = function()
  local h = io.open({str(marker)!r}, 'w')
  h:write('ran')
  h:close()
  return {{}}
end
"""
    proc = direct_bundle(
        version, harness,
        "--lua", str(lua_bin(version)),
        "--format", "json", "demo_preload",
        cwd=tmp, env_extra={"LUA_PATH": str(empty / "?.lua"),
                            "LUA_CPATH": str(empty / "?.so")},
    )
    assert proc.returncode == 0, proc.stderr.decode()
    report = parse_json_report(proc)
    assert report["selected"] == {"stage": "preload"}
    assert "PRELOADED" in findings(report)
    assert not marker.exists(), "preload function ran"
    subcases.append({"id": "R01.b", "status": "pass", "detail": "PRELOADED, function not run"})
