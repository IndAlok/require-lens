"""Files shared by the portable archive, Linux package and prefix installer."""

from pathlib import Path, PurePosixPath
import shutil
import stat
import sys


DOCUMENTS = ("README.md", "LICENSE", "THIRD-PARTY-NOTICES.md", "CHANGELOG.md",
             "CONTRIBUTING.md", "SECURITY.md")
HELPERS = {
    "diagnostics.lua": "src/diagnostics.lua",
    "compile-probe.lua": "src/compile-probe.lua",
    "source-deps.lua": "src/source_deps.lua",
    "observed.lua": "src/observed.lua",
    "luarocks-loader.lua": "examples/adapters/luarocks_loader.lua",
}


def public_files(root, bundle=None):
    checkout = (root / "src/diagnostics.lua").is_file()
    files = {name: root / name for name in ("VERSION", *DOCUMENTS)}
    for name in ("bin/require-lens.py", "bin/windows_job.py"):
        files[name] = root / name
    files["share/require-lens/require-lens.lua"] = bundle or root / (
        "build/require-lens.lua" if checkout else "share/require-lens/require-lens.lua")
    for name, source in HELPERS.items():
        destination = "share/require-lens/" + name
        files[destination] = root / (source if checkout else destination)
    manifest = root / "tools/package-content.txt"
    for name in manifest.read_text(encoding="utf-8").splitlines():
        relative = PurePosixPath(name)
        if (not relative.parts or relative.parts[0] not in ("docs", "examples")
                or ".." in relative.parts or relative.as_posix() != name
                or "\\" in name or name in files):
            raise ValueError(f"invalid package inventory entry: {name!r}")
        source = root
        for part in relative.parts:
            source /= part
            if source.is_symlink():
                raise ValueError(f"symbolic link in package source: {source}")
        files[name] = source
    for path in files.values():
        if not stat.S_ISREG(path.lstat().st_mode):
            raise ValueError(f"not a regular package file: {path}")
    return files


def stage(root, target):
    files = public_files(root)
    files.update({name: root / name for name in (
        "bin/require-lens", "tools/install.sh", "tools/install.py",
        "tools/package_content.py", "tools/package-content.txt")})
    files["Makefile"] = root / "tools/release-Makefile"
    files["share/require-lens/VERSION"] = root / "VERSION"
    for name, source in files.items():
        dest = target / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, dest)
        dest.chmod(0o755 if name.endswith(".sh") or name == "bin/require-lens" else 0o644)


if __name__ == "__main__":
    stage(Path(__file__).resolve().parents[1], Path(sys.argv[1]))
