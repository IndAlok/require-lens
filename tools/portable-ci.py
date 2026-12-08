#!/usr/bin/env python3
"""Build pinned stock Lua and test the portable archive from a clean directory."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
WINDOWS = os.name == "nt"


def build_lua(version, tmp):
    key = version.replace(".", "_")
    expected = re.search(rf"^LUA_{key}_SHA := (\w+)$",
                         (ROOT / "Makefile").read_text(), re.M).group(1)
    name = f"lua-{version}.tar.gz"
    archive = tmp / name
    with urllib.request.urlopen(f"https://www.lua.org/ftp/{name}", timeout=45) as response:
        archive.write_bytes(response.read())
    assert hashlib.sha256(archive.read_bytes()).hexdigest() == expected
    with tarfile.open(archive) as tar:
        tar.extractall(tmp, filter="data")
    source = tmp / f"lua-{version}" / "src"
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
    first, second = tmp / "app space", tmp / "installed"
    cwd = tmp / "outside"
    for directory in (first, second, cwd):
        directory.mkdir()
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

    def scan(name, expected):
        result = subprocess.run([*command, name], cwd=cwd, env=env,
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
    shutil.copyfile(lua, cwd / "native.dll")
    code = 3 if sys.platform == "linux" else 1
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
    has_symbols = sys.platform == "darwin" or has_pe_tools
    print("Native symbols:", "checked" if has_symbols else "unavailable; conservative result")
    healthy = scan("valid", 0 if has_symbols else 3)
    assert healthy["selected"]["stage"] == "c"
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
        imported = "lua_newuserdatauv" if "5.3" in subprocess.check_output(
            [str(lua), "-e", "print(_VERSION)"], env=clean_env, cwd=cwd, text=True
        ) else "lua_newuserdata"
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
        else:
            compiler = ["cc", "-bundle", "-undefined", "dynamic_lookup", str(source),
                        "-o", str(abi)]
        subprocess.run(compiler, cwd=tmp, check=True)
        assert any(f["code"] == "ABI_IMPORT_HINT" and imported in f["evidence"]
                   for f in scan("abi", 3)["findings"])
    if not WINDOWS:
        os.mkfifo(cwd / "fifo.dll")
        assert scan("fifo", 3)["selected"] is None
    print("Portable archive passed real require, shadowing, init, miss and native checks.")


def pack(output, bundle=None):
    version = (ROOT / "VERSION").read_text().strip()
    name = f"require-lens-{version}"
    output.mkdir(parents=True, exist_ok=True)
    archive = output / f"{name}-portable.zip"
    files = {
        "bin/require-lens.py": ROOT / "bin/require-lens.py",
        "share/require-lens/require-lens.lua": bundle or ROOT / "build/require-lens.lua",
        "examples/ci/check-module.sh": ROOT / "examples/ci/check-module.sh",
    }
    for filename in ("VERSION", "LICENSE", "THIRD-PARTY-NOTICES.md", "README.md", "CHANGELOG.md"):
        files[filename] = ROOT / filename
    for path in (ROOT / "docs").glob("*.md"):
        files[f"docs/{path.name}"] = path
    with zipfile.ZipFile(archive, "w") as out:
        for filename, path in sorted(files.items()):
            entry = zipfile.ZipInfo(f"{name}/{filename}")
            if filename.endswith(".sh"):
                entry.external_attr = 0o100755 << 16
            out.writestr(entry, path.read_bytes().replace(b"\r\n", b"\n"),
                         compress_type=zipfile.ZIP_DEFLATED)
    return archive


def build_bundle(lua, target):
    subprocess.run([str(lua), "-E", "tools/bundle.lua", "src", str(target),
                    (ROOT / "VERSION").read_text().strip()], cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=("pack", "pack-ci", "5.3.6", "5.4.8", "5.5.1"))
    parser.add_argument("lua", nargs="?", type=Path)
    parser.add_argument("--archive-dir", type=Path)
    args = parser.parse_args()
    if args.operation == "pack":
        print(pack(Path("dist")))
        return
    with tempfile.TemporaryDirectory(prefix="require-lens ci ") as directory:
        tmp = Path(directory)
        if args.operation == "pack-ci":
            bundle = tmp / "require-lens.lua"
            build_bundle(build_lua("5.3.6", tmp), bundle)
            print(pack(Path("dist"), bundle))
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


if __name__ == "__main__":
    main()
