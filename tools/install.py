#!/usr/bin/env python3
"""Install the Linux package into a trusted, caller-owned prefix."""

import argparse
import fcntl
import hashlib
import json
from pathlib import Path, PurePosixPath
import os
import shutil
import stat
import tempfile

from package_content import DOCUMENTS, HELPERS, public_files

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = "share/require-lens/install-manifest.txt"
BASE_FILES = {
    "bin/require-lens", "bin/require-lens.py", "bin/windows_job.py",
    "share/require-lens/require-lens.lua", "share/require-lens/VERSION",
    *("share/require-lens/" + name for name in HELPERS),
    *("share/doc/require-lens/" + name for name in DOCUMENTS),
}
TREES = ("share/doc/require-lens/docs/", "share/doc/require-lens/examples/")


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(65536), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def validate_relative(relative):
    if not isinstance(relative, str):
        raise ValueError("invalid manifest path")
    path = PurePosixPath(relative)
    if path.is_absolute() or str(path) != relative or ".." in path.parts:
        raise ValueError("invalid manifest path")
    if relative not in BASE_FILES and not relative.startswith(TREES):
        raise ValueError(f"path is outside the install manifest scope: {relative}")
    return path


def inspect(prefix, relative):
    path = prefix
    parts = PurePosixPath(relative).parts
    for index, component in enumerate(parts):
        path /= component
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        expected = stat.S_ISDIR if index < len(parts) - 1 else stat.S_ISREG
        if not expected(info.st_mode):
            raise ValueError(f"unexpected file type or symbolic link: {path}")
    return path


def read_manifest(manifest):
    if not manifest.exists():
        return {}
    try:
        data = json.loads(manifest.read_text())
    except json.JSONDecodeError as exc:
        raise ValueError("legacy manifest requires review and removal before using this installer") from exc
    if not isinstance(data, dict) or data.get("format") != 2 or not isinstance(data.get("files"), dict):
        raise ValueError("unsupported install manifest")
    files = data["files"]
    for name, value in files.items():
        validate_relative(name)
        if not isinstance(value, str) or len(value) != 64 or any(c not in "0123456789abcdef" for c in value):
            raise ValueError(f"invalid digest for {name}")
    return files


def source_files():
    sources = {"bin/require-lens": ROOT / "bin/require-lens"}
    for name, path in public_files(ROOT).items():
        if name == "VERSION":
            name = "share/require-lens/VERSION"
        elif name in DOCUMENTS or name.startswith(("docs/", "examples/")):
            name = "share/doc/require-lens/" + name
        validate_relative(name)
        sources[name] = path
    return sources


def install_or_remove(action, prefix):
    manifest = inspect(prefix, MANIFEST)
    if action == "uninstall" and not manifest.is_file():
        raise ValueError(f"no install manifest at {manifest}")
    old = read_manifest(manifest)
    sources = source_files() if action == "install" else {}
    new = {name: digest(path) for name, path in sources.items()}
    paths = {name: inspect(prefix, name) for name in old.keys() | new.keys()}
    for name, path in paths.items():
        if not path.exists():
            continue
        if name not in old:
            raise ValueError(f"installation would overwrite an unowned file: {path}")
        if digest(path) != old[name]:
            raise ValueError(f"installed file was modified: {path}")

    for name, source in sources.items():
        path = paths[name]
        path.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temporary:
            staged = Path(temporary.name)
        try:
            shutil.copyfile(source, staged)
            staged.chmod(0o755 if name.endswith(".sh") or name == "bin/require-lens" else 0o644)
            if name in old:
                staged.replace(path)
            else:
                os.link(staged, path)
        finally:
            staged.unlink(missing_ok=True)
    for name in sorted(old.keys() - new.keys()):
        paths[name].unlink(missing_ok=True)

    if action == "install":
        manifest.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile("w", dir=manifest.parent, delete=False) as temporary:
            json.dump({"format": 2, "files": new}, temporary, sort_keys=True, indent=2)
        Path(temporary.name).replace(manifest)
    else:
        manifest.unlink()
    print(f"{'installed into' if action == 'install' else 'uninstalled from'} {prefix}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("install", "uninstall"))
    parser.add_argument("prefix", type=Path)
    args = parser.parse_args()
    try:
        prefix = args.prefix.absolute()
        if args.action == "install":
            prefix.mkdir(parents=True, exist_ok=True)
        fd = os.open(prefix, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            install_or_remove(args.action, prefix)
        finally:
            os.close(fd)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
