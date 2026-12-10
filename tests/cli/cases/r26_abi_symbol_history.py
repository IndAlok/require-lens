from pathlib import Path

from rl_harness import build_c_module, findings, lens, parse_json_report

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "c"
LEGACY_51_SYMBOLS = (
    "lua_getfenv", "lua_setfenv", "lua_equal", "lua_lessthan", "lua_objlen",
    "lua_call", "lua_pcall", "lua_cpcall", "lua_yield", "luaL_register",
)


def abi_evidence(report: dict) -> list[str]:
    return [item["evidence"] for item in report["findings"]
            if item["code"] == "ABI_IMPORT_HINT"]


def inspect(version: str, module: str, source: Path, include_version: str,
            tmp: Path) -> tuple[object, dict]:
    path = tmp / (module + ".so")
    build_c_module(version, source, path, include_version=include_version)
    proc = lens(version, module, lua_path=str(tmp / "empty/?.lua"),
                cpath=str(tmp / "?.so"), cwd=tmp)
    return proc, parse_json_report(proc)


def run(version: str, tmp: Path, subcases: list[dict]) -> None:
    legacy51, report51 = inspect(
        version, "legacy51_api", FIXTURES / "legacy51_api.c", "5.1.5", tmp)
    evidence51 = abi_evidence(report51)
    if version in {"5.1.5", "luajit-2.1"}:
        assert not evidence51, evidence51
    else:
        assert legacy51.returncode == 3, legacy51.stderr.decode("utf-8", "replace")
        for symbol in LEGACY_51_SYMBOLS:
            assert any(symbol in item for item in evidence51), (symbol, evidence51)
    subcases.append({"id": "R26.puc-5.1-api", "status": "pass",
                     "detail": "compiled old imports are only hinted for later PUC runtimes"})

    legacy53, report53 = inspect(
        version, "legacy53_uservalue", FIXTURES / "legacy53_uservalue.c", "5.3.6", tmp)
    evidence53 = abi_evidence(report53)
    if version in {"5.1.5", "5.4.8", "5.4.8-int32", "5.5.1"}:
        assert legacy53.returncode == 3, legacy53.stderr.decode("utf-8", "replace")
        expected = ["lua_getuservalue", "lua_setuservalue"]
        if version in {"5.4.8", "5.4.8-int32", "5.5.1"}:
            expected.append("lua_newuserdata")
        for symbol in expected:
            assert any(symbol in item for item in evidence53), (symbol, evidence53)
    elif version == "5.3.6":
        assert not evidence53, evidence53
    subcases.append({"id": "R26.puc-5.3-uservalue", "status": "pass",
                     "detail": "5.4 userdata API removals match compiled imports"})

    legacy54, report54 = inspect(
        version, "legacy54_resetthread", FIXTURES / "legacy54_resetthread.c", "5.4.8", tmp)
    evidence54 = abi_evidence(report54)
    if version in {"5.1.5", "5.2.4", "5.3.6", "5.5.1"}:
        assert legacy54.returncode == 3, legacy54.stderr.decode("utf-8", "replace")
        assert any("lua_resetthread" in item for item in evidence54), evidence54
    elif version == "5.4.8":
        assert not evidence54, evidence54
    subcases.append({"id": "R26.puc-5.4-resetthread", "status": "pass",
                     "detail": "5.5 resetthread macro is distinguished from old binaries"})
