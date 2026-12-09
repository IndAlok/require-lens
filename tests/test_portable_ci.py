"""Security regression tests for the source archive extractor used in CI."""
import io
import importlib.util
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("portable_ci", ROOT / "tools/portable-ci.py")
portable_ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(portable_ci)


def make_archive(path, entries):
    with tarfile.open(path, mode="w:gz") as archive:
        for name, kind, data in entries:
            member = tarfile.TarInfo(name)
            member.type = kind
            if kind == tarfile.REGTYPE:
                member.size = len(data)
                archive.addfile(member, io.BytesIO(data))
            else:
                archive.addfile(member)


class SourceArchiveTests(unittest.TestCase):
    def test_extracts_regular_source_tree(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "source.tar.gz"
            make_archive(archive, [
                ("lua-5.4.8/", tarfile.DIRTYPE, b""),
                ("lua-5.4.8/src/lua.c", tarfile.REGTYPE, b"int main(void) {}\n"),
            ])
            destination = root / "source"
            portable_ci.extract_source_archive(archive, destination)
            self.assertEqual(
                (destination / "lua-5.4.8/src/lua.c").read_bytes(),
                b"int main(void) {}\n",
            )

    def test_rejects_parent_path(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "source.tar.gz"
            make_archive(archive, [("../outside", tarfile.REGTYPE, b"bad")])
            with self.assertRaisesRegex(ValueError, "unsafe path"):
                portable_ci.extract_source_archive(archive, root / "source")
            self.assertFalse((root / "outside").exists())

    def test_rejects_links_and_special_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "source.tar.gz"
            link = tarfile.TarInfo("lua-5.4.8/link")
            link.type = tarfile.SYMTYPE
            link.linkname = "../../outside"
            with tarfile.open(archive, mode="w:gz") as output:
                output.addfile(link)
            with self.assertRaisesRegex(ValueError, "link or special"):
                portable_ci.extract_source_archive(archive, root / "source")

    def test_rejects_duplicate_paths(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "source.tar.gz"
            make_archive(archive, [
                ("lua-5.4.8/file.c", tarfile.REGTYPE, b"one"),
                ("lua-5.4.8/file.c", tarfile.REGTYPE, b"two"),
            ])
            with self.assertRaisesRegex(ValueError, "duplicate path"):
                portable_ci.extract_source_archive(archive, root / "source")

    def test_rejects_current_directory_member(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "source.tar.gz"
            make_archive(archive, [(".", tarfile.DIRTYPE, b"")])
            with self.assertRaisesRegex(ValueError, "unsafe path"):
                portable_ci.extract_source_archive(archive, root / "source")

    def test_source_hash_mismatch_is_an_error(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / "source.tar.gz"
            archive.write_bytes(b"not the pinned archive")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                portable_ci.verify_source_archive(archive, "0" * 64)


class PortablePackageTests(unittest.TestCase):
    def test_nested_schema_is_in_portable_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = portable_ci.pack(
                Path(temporary), ROOT / "build/require-lens.lua")
            with zipfile.ZipFile(archive) as package:
                names = set(package.namelist())
                root = "require-lens-" + (ROOT / "VERSION").read_text().strip()
                schema = root + "/docs/schemas/require-lens-report-v1.schema.json"
                schema_v2 = root + "/docs/schemas/require-lens-report-v2.schema.json"
                readme = root + "/docs/report-schema.md"
                adapter = root + "/examples/adapters/fennel_cache.lua"
                compiler = root + "/share/require-lens/compile-probe.lua"
                source_deps = root + "/share/require-lens/source-deps.lua"
                self.assertIn(schema, names)
                self.assertIn(schema_v2, names)
                self.assertIn(readme, names)
                self.assertIn(adapter, names)
                self.assertIn(compiler, names)
                self.assertIn(source_deps, names)
                self.assertIn(b"schemas/require-lens-report-v1.schema.json",
                              package.read(readme))


if __name__ == "__main__":
    unittest.main()
