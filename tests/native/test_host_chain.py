"""Compile a local dependency chain and inspect it. Do not load the fixture."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys


def run(lua, launcher, root):
    root.mkdir()
    libs = root / "deps"
    libs.mkdir()
    exports = "__declspec(dllexport) " if os.name == "nt" else ""
    imports = "__declspec(dllimport) " if os.name == "nt" else ""
    names = ("rl_fixture_leaf", "rl_fixture_middle", "rl_fixture_root")
    sources = (exports + "int leaf_value(void) { return 41; }",
               imports + "int leaf_value(void); " + exports + "int middle_value(void) { return 1 + leaf_value(); }",
               imports + "int middle_value(void); " + exports + "int luaopen_rl_fixture_root(void *L) { return middle_value() != 42; }")

    def compile_(command):
        subprocess.run(command, cwd=root, timeout=60, check=True,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    if os.name == "nt":
        # Standard application-directory candidates belong beside the executable, not the module.
        executable = root / "app" / "lua.exe"
        executable.parent.mkdir()
        shutil.copyfile(lua, executable)
        for sibling in Path(lua).parent.glob("*.dll"):
            if sibling.name.lower().startswith(("lua", "luajit")):
                shutil.copyfile(sibling, executable.parent / sibling.name)
        ext = ".dll"
    else:
        executable = lua
        ext = ".dylib" if sys.platform == "darwin" else ".so"

    for index, (name, source) in enumerate(zip(names, sources)):
        src = root / (name + ".c")
        src.write_text(source)
        if os.name == "nt":
            output = (executable.parent if index < 2 else root) / (name + ext)
            command = ["cl.exe", "/nologo", "/LD", str(src), "/link", "/OUT:" + str(output),
                       "/IMPLIB:" + str(root / (name + ".lib"))]
            if index:
                command.append(str(root / (names[index - 1] + ".lib")))
            if index == 2:
                command.append("/EXPORT:luaopen_fixture_alias=rl_fixture_middle.middle_value")
        elif sys.platform == "darwin":
            output = (libs if index < 2 else root) / (name + ext)
            command = ["cc", "-bundle" if index == 2 else "-dynamiclib", str(src), "-o", str(output)]
            if index < 2:
                command.append("-Wl,-install_name,@rpath/" + output.name)
            if index:
                command.append(str(libs / (names[index - 1] + ext)))
            if index == 2:
                command.append("-Wl,-rpath,@loader_path/deps")
        else:
            output = (libs if index < 2 else root) / (name + ext)
            command = ["cc", "-shared", "-fPIC", "-nostdlib", str(src), "-o", str(output),
                       "-Wl,-soname," + output.name]
            if index:
                command += ["-L" + str(libs), "-l:" + names[index - 1] + ext]
            if index == 2:
                command.append("-Wl,--disable-new-dtags,-rpath,$ORIGIN/deps")
        compile_(command)
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith(("LUA_", "LD_LIBRARY_PATH"))}
    env.update(LUA_PATH=str(root / "absent/?.lua"), LUA_CPATH=str(root / ("?" + ext)))

    def scan():
        cmd = [sys.executable, "-I", "-S", str(launcher), "--lua", str(executable),
               "--format", "json", "--native-dependencies", names[2]]
        proc = subprocess.run(cmd, cwd=root, env=env, capture_output=True, timeout=45)
        assert proc.returncode == 0, (proc.stdout, proc.stderr)
        report = json.loads(proc.stdout)
        assert report["kind"] == "native-dependencies" and report["schema_version"] == 2
        return report

    source, transitive = (("application_directory", "application_directory") if os.name == "nt" else
                          ("image_rpath", "ancestor_rpath") if sys.platform == "darwin" else
                          ("rpath", "ancestor_rpath"))
    report = scan()
    middle = next(e for e in report["edges"] if e["from"] == 1 and e["needed"].endswith(names[1] + ext)
                  and e["source"] == source and e["state"] == "candidate")
    leaf = next(e for e in report["edges"] if e["from"] == middle["to"] and e["needed"].endswith(names[0] + ext)
                and e["source"] == transitive and e["state"] == "candidate")
    if os.name == "nt":
        assert {"symbol": "luaopen_fixture_alias", "target": "rl_fixture_middle.middle_value"} in report["objects"][0]["forwarders"]
    if sys.platform == "darwin":
        image = report["objects"][middle["to"] - 1]
        assert image["install_name"] == "@rpath/" + names[1] + ext and image["targets"]
    Path(leaf["path"]).rename(root / "held-library")
    missing = scan()
    assert any(e["needed"].endswith(names[0] + ext) and e["state"] == "missing" for e in missing["edges"])
    print("Native chain: direct and transitive candidates and missing private library verified")
