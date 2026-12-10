"""Security regression tests for the source archive extractor used in CI."""
import io
import importlib.util
import random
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
launcher_spec = importlib.util.spec_from_file_location(
    "require_lens_launcher", ROOT / "bin/require-lens.py")
portable_launcher = importlib.util.module_from_spec(launcher_spec)
launcher_spec.loader.exec_module(portable_launcher)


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
            bundle = Path(temporary) / "require-lens.lua"
            bundle.write_text("return {}\n", encoding="utf-8")
            archive = portable_ci.pack(
                Path(temporary), bundle)
            with zipfile.ZipFile(archive) as package:
                names = set(package.namelist())
                root = "require-lens-" + (ROOT / "VERSION").read_text().strip()
                schema = root + "/docs/schemas/require-lens-report-v1.schema.json"
                schema_v2 = root + "/docs/schemas/require-lens-report-v2.schema.json"
                schema_v3 = root + "/docs/schemas/require-lens-report-v3.schema.json"
                schema_v4 = root + "/docs/schemas/require-lens-report-v4.schema.json"
                snapshot_schema = root + "/docs/schemas/require-lens-snapshot-v1.schema.json"
                readme = root + "/docs/report-schema.md"
                adapter = root + "/examples/adapters/fennel_cache.lua"
                luarocks_adapter = root + "/examples/adapters/luarocks_loader.lua"
                neovim_adapter = root + "/examples/adapters/neovim.lua"
                openresty_adapter = root + "/examples/adapters/openresty.lua"
                compiler = root + "/share/require-lens/compile-probe.lua"
                source_deps = root + "/share/require-lens/source-deps.lua"
                self.assertIn(schema, names)
                self.assertIn(schema_v2, names)
                self.assertIn(schema_v3, names)
                self.assertIn(schema_v4, names)
                self.assertIn(snapshot_schema, names)
                self.assertIn(readme, names)
                self.assertIn(adapter, names)
                self.assertIn(luarocks_adapter, names)
                self.assertIn(neovim_adapter, names)
                self.assertIn(openresty_adapter, names)
                self.assertIn(compiler, names)
                self.assertIn(source_deps, names)
                self.assertIn(b"schemas/require-lens-report-v1.schema.json",
                              package.read(readme))


class PortableSymbolTests(unittest.TestCase):
    def test_macho_imports_include_prebound_lazy_symbols(self):
        output = (
            "0000000100003f40 (__TEXT,__text) external _luaopen_abi\n"
            "9005cea4 (prebound undefined [lazy bound]) external "
            "_lua_newuserdata (from liblua.5.3.dylib)\n"
        )
        exports, imports = portable_launcher.parse_macho_symbols(output)
        self.assertEqual(exports, ["luaopen_abi"])
        self.assertEqual(imports, ["lua_newuserdata"])

    def test_macho_import_parser_accepts_unbound_symbols(self):
        output = "                 (undefined) external _lua_newuserdatauv\n"
        self.assertEqual(portable_launcher.parse_macho_symbols(output),
                         ([], ["lua_newuserdatauv"]))


class CompileProbeProtocolTests(unittest.TestCase):
    def test_accepts_unix_and_windows_line_endings(self):
        self.assertEqual(portable_launcher.decode_compile_response(b"OK\n"),
                         ("OK", None))
        self.assertEqual(portable_launcher.decode_compile_response(b"OK\r\n"),
                         ("OK", None))

    def test_rejects_malformed_line_endings_and_output(self):
        for output in (b"OK", b"OK\r", b"OK\n\n", b"OK\r\r\n", b"OK\xff\n"):
            with self.subTest(output=output):
                response, error = portable_launcher.decode_compile_response(output)
                self.assertIsNone(response)
                self.assertIsInstance(error, str)


class NativeHeaderFuzzTests(unittest.TestCase):
    def test_mutated_binary_headers_return_bounded_results(self):
        rng = random.Random(0x524C)
        magics = (
            b"\x7fELF", b"MZ", b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe",
            b"\xca\xfe\xba\xbe", b"\xbf\xba\xfe\xca",
        )
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "candidate.bin"
            for index in range(600):
                data = bytearray(rng.randbytes(rng.randrange(0, 2049)))
                if index % 3 == 0:
                    magic = magics[rng.randrange(len(magics))]
                    data[:len(magic)] = magic
                path.write_bytes(data)
                for target_cpu in (None, 0x01000007, 0x0100000C):
                    result = portable_launcher.identity(path, target_cpu)
                    self.assertTrue(result is None or (
                        isinstance(result, tuple) and len(result) == 3),
                        "native header parser returned an invalid result")

    def test_mutated_macho_symbol_text_is_bounded(self):
        rng = random.Random(0x4D414348)
        alphabet = " ()[]_abcdefghijklmnopqrstuvwxyz0123456789\n"
        for _ in range(600):
            output = "".join(rng.choice(alphabet) for _ in range(rng.randrange(0, 2049)))
            exports, imports = portable_launcher.parse_macho_symbols(output)
            self.assertLessEqual(len(exports), len(output))
            self.assertLessEqual(len(imports), len(output))


if __name__ == "__main__":
    unittest.main()
