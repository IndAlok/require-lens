"""Security regression tests for the source archive extractor used in CI."""
import io
import importlib.util
import os
import random
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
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
    def test_unlisted_files_stay_out_of_both_archives(self):
        import package_content
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            root = base / "checkout"
            for name in (*package_content.DOCUMENTS, "VERSION", "bin/require-lens.py", "bin/windows_job.py",
                         "bin/require-lens", "tools/release-Makefile", "tools/install.sh",
                         "tools/install.py", "tools/package_content.py", "build/require-lens.lua",
                         *package_content.HELPERS.values(),
                         "docs/public.md", "docs/local-notes.md", "examples/local-result.log"):
                source = root / name
                source.parent.mkdir(parents=True, exist_ok=True)
                source.write_bytes(b"1.0.0\n")
            (root / "tools/package-content.txt").write_text("docs/public.md\n")
            stage = base / "stage"
            package_content.stage(root, stage)
            self.assertTrue((stage / "docs/public.md").is_file())
            self.assertFalse((stage / "docs/local-notes.md").exists())
            self.assertFalse((stage / "examples/local-result.log").exists())
            with patch.object(portable_ci, "ROOT", root):
                with zipfile.ZipFile(portable_ci.pack(base)) as package:
                    names = package.namelist()
                    self.assertIn("require-lens-1.0.0/docs/public.md", names)
                    self.assertFalse(any("local-" in name for name in names))

    def test_public_inventory(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / "require-lens.lua"
            bundle.write_bytes(b"return {}\r\n")
            archive = portable_ci.pack(root, bundle)
            original = archive.read_bytes()
            self.assertEqual(portable_ci.pack(root, bundle).read_bytes(), original)
            prefix = "require-lens-" + (ROOT / "VERSION").read_text().strip() + "/"
            with zipfile.ZipFile(archive) as package:
                names = [name[len(prefix):] for name in package.namelist()]
                self.assertEqual(names, sorted(set(names)))
                inventory = (ROOT / "tools/package-content.txt").read_text().splitlines()
                self.assertEqual({name for name in names if
                                  name.startswith(("examples/", "docs/"))}, set(inventory))
                self.assertTrue({"share/require-lens/observed.lua", "share/require-lens/luarocks-loader.lua",
                                 "bin/require-lens.py", "bin/windows_job.py",
                                 "docs/schemas/require-lens-report-v1.schema.json",
                                 "docs/schemas/require-lens-batch-v1.schema.json",
                                 "docs/schemas/require-lens-observation-v1.schema.json",
                                 "docs/schemas/require-lens-native-dependencies-v1.schema.json",
                                 "docs/schemas/require-lens-native-dependencies-v2.schema.json"}
                                .issubset(names))
                self.assertEqual(package.read(prefix + "share/require-lens/require-lens.lua"),
                                 bundle.read_bytes())
                self.assertEqual(package.read(prefix + "docs/report-schema.md"),
                                 (ROOT / "docs/report-schema.md").read_bytes())


class NativeDeclarationTests(unittest.TestCase):
    def inspect(self, data, target, metadata=False):
        with tempfile.TemporaryDirectory() as tmp:
            candidate = Path(tmp) / "binary"
            candidate.write_bytes(data)
            return portable_launcher.dependency_declarations(candidate, target, metadata)

    def test_macho_load_commands(self):
        cpu = 0x100000c
        commands = bytearray()
        entries = [(0x8000001c, b"@loader_path/lib"), (0x80000018, b"@rpath/helper.dylib"),
                   (0x8000001f, b"@executable_path/more.dylib")]
        for kind, name in entries:
            offset = 12 if kind == 0x8000001c else 24
            length = (offset + len(name) + 8) & ~7
            commands += (struct.pack("<III", kind, length, offset) + bytes(offset - 12)
                         + name + bytes(length - offset - len(name)))
        header = struct.pack("<IIIIIIII", 0xfeedfacf, cpu, 0, 8, 3, len(commands), 0, 0)
        self.assertEqual(self.inspect(header + commands, ("Mach-O", cpu, None)),
                         ("Mach-O", [("rpath", entries[0][1]), ("weak_load", entries[1][1]),
                                      ("reexport", entries[2][1])]))
        self.assertIsNone(self.inspect(header + commands[:-1], ("Mach-O", cpu, None)))
        self.assertIsNone(self.inspect(header + commands, ("Mach-O", 0x1000007, None)))

    def test_macho_install_name_and_build_target(self):
        cpu = 0x100000c
        name = b"@rpath/middle.dylib\0"
        size = (24 + len(name) + 7) & ~7
        identity = struct.pack("<6I", 0xd, size, 24, 0, 0, 0) + name + bytes(size - 24 - len(name))
        target = struct.pack("<6I", 0x32, 24, 1, 0xb0100, 0xd0201, 0)
        older = struct.pack("<4I", 0x24, 16, 0xa0d00, 0xa0f00)
        for cmd, expected in ((target, b"1:11.1.0:13.2.1"), (older, b"1:10.13.0:10.15.0")):
            cmds = identity + cmd
            header = struct.pack("<8I", 0xfeedfacf, cpu, 0, 6, 2, len(cmds), 0, 0)
            self.assertEqual(self.inspect(header + cmds, ("Mach-O", cpu, None), True),
                             ("Mach-O", [("install_name", name[:-1]), ("build", expected)]))
        invalid_tools = struct.pack("<6I", 0x32, 24, 1, 0xb0100, 0xd0201, 3)
        header = struct.pack("<8I", 0xfeedfacf, cpu, 0, 6, 1, 24, 0, 0)
        self.assertIsNone(self.inspect(header + invalid_tools, ("Mach-O", cpu, None), True))

    def test_pe_imports_and_delay_imports(self):
        for magic, machine, optional_size, start in ((0x10b, 0x14c, 224, 96),
                                                     (0x20b, 0x8664, 240, 112)):
            data = bytearray(1024)
            data[:2] = b"MZ"; struct.pack_into("<I", data, 60, 64)
            data[64:68] = b"PE\0\0"
            struct.pack_into("<HH", data, 68, machine, 1)
            struct.pack_into("<HH", data, 84, optional_size, 0x2000)
            struct.pack_into("<H", data, 88, magic)
            struct.pack_into("<I", data, 88 + start - 4, 16)
            struct.pack_into("<II", data, 88 + start + 8, 0x1000, 40)
            struct.pack_into("<II", data, 88 + start + 13 * 8, 0x1040, 64)
            struct.pack_into("<IIII", data, 88 + optional_size + 8, 512, 0x1000, 512, 512)
            struct.pack_into("<I", data, 512 + 12, 0x1100)
            struct.pack_into("<II", data, 576, 1, 0x1120)
            data[768:777] = b"first.dll"
            data[800:809] = b"later.dll"
            self.assertEqual(self.inspect(data, ("PE", machine, None)),
                             ("PE", [("import", b"first.dll"), ("delay_import", b"later.dll")]))
            struct.pack_into("<II", data, 88 + start, 0x1160, 0x90)
            struct.pack_into("<5I", data, 864 + 20, 1, 1, 0x1190, 0x1194, 0x1198)
            struct.pack_into("<IIH", data, 912, 0x11c0, 0x11a0, 0)
            data[928:942] = b"luaopen_alias\0"
            data[960:972] = b"provider.#9\0"
            expected = ("forward", b"luaopen_alias\0provider.#9")
            self.assertIn(expected, self.inspect(data, ("PE", machine, None), True)[1])
            struct.pack_into("<I", data, 912, 0x1000)
            self.assertNotIn(expected, self.inspect(data, ("PE", machine, None), True)[1])
            struct.pack_into("<H", data, 920, 5)
            limited = self.inspect(data, ("PE", machine, None), True)[1]
            self.assertIn(("export_limit", b"1"), limited)
            self.assertIn(("import", b"first.dll"), limited)
            struct.pack_into("<I", data, 576, 0)
            self.assertIsNone(self.inspect(data, ("PE", machine, None)))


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


class SnapshotInputTests(unittest.TestCase):
    def test_version_lookup_is_bounded_and_skips_special_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            share = root / "share/require-lens"
            share.mkdir(parents=True)
            (share / "VERSION").write_text("1.0.0\n", encoding="utf-8")
            self.assertEqual(portable_launcher.read_install_version(root), "1.0.0")
            if hasattr(os, "mkfifo"):
                os.mkfifo(root / "VERSION")
                self.assertEqual(portable_launcher.read_install_version(root), "1.0.0")

    def test_lua_init_names_are_removed_case_insensitively(self):
        for name in ("LUA_INIT", "lua_init", "Lua_Init_5_4", "lua_init_5_9"):
            with self.subTest(name=name):
                self.assertTrue(portable_launcher.is_lua_init_name(name))
        for name in ("LUA_INITIAL", "LUA_INIT_5_10", "NOT_LUA_INIT"):
            with self.subTest(name=name):
                self.assertFalse(portable_launcher.is_lua_init_name(name))

    def test_regular_snapshot_input_is_bounded_and_fifo_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            snapshot = root / "snapshot.json"
            snapshot.write_bytes(b"{}")
            self.assertEqual(portable_launcher.read_snapshot(snapshot), b"{}")
            oversized = root / "oversized.json"
            with oversized.open("wb") as output:
                output.truncate(portable_launcher.SNAPSHOT_LIMIT + 1)
            with self.assertRaisesRegex(ValueError, "8 MiB"):
                portable_launcher.read_snapshot(oversized)
            if hasattr(os, "mkfifo"):
                fifo = root / "snapshot.fifo"
                os.mkfifo(fifo)
                with self.assertRaisesRegex(ValueError, "cannot read snapshot"):
                    portable_launcher.read_snapshot(fifo)
                raced = root / "snapshot-raced.json"
                raced.write_bytes(b"{}")
                replacement = root / "replacement.fifo"
                os.mkfifo(replacement)
                real_open = os.open

                def replace_after_stat(path, flags, *args, **kwargs):
                    if os.fspath(path) == str(raced):
                        raced.unlink()
                        replacement.replace(raced)
                    return real_open(path, flags, *args, **kwargs)

                with patch.object(portable_launcher.os, "open", side_effect=replace_after_stat):
                    with self.assertRaisesRegex(ValueError, "cannot read snapshot"):
                        portable_launcher.read_snapshot(raced)

    def test_snapshot_comparison_protocol_rejects_inconsistent_or_sensitive_values(self):
        report = {
            "schema_version": 1,
            "operation": "compare-snapshots",
            "outcome": "different",
            "changes": [{
                "path": "/package/path", "state": "changed",
                "before_type": "string", "after_type": "string",
                "before_length": 1, "after_length": 2,
            }],
            "truncated": False,
            "values_included": False,
            "limits": {"entry_limit": 4096, "change_limit": 4096,
                       "truncated": False},
        }
        self.assertTrue(portable_launcher.valid_snapshot_comparison(report))
        invalid = []
        invalid.append({**report, "schema_version": True})
        invalid.append({**report, "values_included": True})
        invalid.append({**report, "outcome": "identical"})
        invalid.append({**report, "changes": [{
            **report["changes"][0], "before": "private value",
        }]})
        invalid.append({**report, "changes": [{
            **report["changes"][0], "before": None,
        }]})
        invalid.append({**report, "left_runtime": "\ud800"})
        for candidate in invalid:
            with self.subTest(candidate=candidate):
                self.assertFalse(portable_launcher.valid_snapshot_comparison(candidate))

    def test_one_closed_stream_does_not_keep_waking_the_supervisor(self):
        event = portable_launcher.threading.Event
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            finish = root / "finish"

            class CompletionEvent(event):
                generation = 0
                delivered = -1

                def set(self):
                    self.generation += 1
                    super().set()

                def wait(self, timeout=None):
                    ready = super().wait(timeout)
                    if ready:
                        if self.generation == self.delivered:
                            raise AssertionError("same pipe completion delivered twice")
                        self.delivered = self.generation
                    elif self.generation and not finish.exists():
                        finish.touch()
                    return ready

            child = ("import os,sys,time\nos.close(2)\n"
                     "while not os.path.exists(sys.argv[1]): time.sleep(0.005)\n"
                     "sys.stdout.buffer.write(b'done')")
            with patch.object(portable_launcher, "threading", wraps=portable_launcher.threading) as threads:
                threads.Event.side_effect = (CompletionEvent(), event(), event())
                result = portable_launcher.run_bounded_process(
                    [sys.executable, "-I", "-S", "-c", child, str(finish)], root,
                    os.environ.copy(), 5, 1024, 1024)
            self.assertEqual(result, (b"done", b"", 0))

    def test_bounded_subprocess_output_timeout_and_exit_race(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            env = os.environ.copy()
            overflow = [sys.executable, "-c", "import sys; sys.stdout.write('x' * 2000000)"]
            with self.assertRaisesRegex(ValueError, "output limit"):
                portable_launcher.run_bounded_process(
                    overflow, root, env, 3, 1024, 1024)
            hanging = [sys.executable, "-c", "import time; time.sleep(10)"]
            started = time.monotonic()
            with self.assertRaisesRegex(ValueError, "0.1 second limit"):
                portable_launcher.run_bounded_process(
                    hanging, root, env, 0.1, 1024, 1024)
            self.assertLess(time.monotonic() - started, 3)
            class InterruptingTime:
                calls = 0

                @staticmethod
                def monotonic():
                    InterruptingTime.calls += 1
                    if InterruptingTime.calls == 2:
                        raise KeyboardInterrupt
                    return time.monotonic()

            with patch.object(portable_launcher, "time", InterruptingTime):
                with self.assertRaises(KeyboardInterrupt):
                    portable_launcher.run_bounded_process(
                        hanging, root, env, 10, 1024, 1024)
            real_start = portable_launcher.threading.Thread.start
            starts = 0

            def interrupt_second_reader(thread):
                nonlocal starts
                starts += 1
                if starts == 2:
                    raise KeyboardInterrupt
                return real_start(thread)

            with patch.object(portable_launcher.threading.Thread, "start",
                              interrupt_second_reader):
                with self.assertRaises(KeyboardInterrupt):
                    portable_launcher.run_bounded_process(
                        hanging, root, env, 10, 1024, 1024)
            if os.name == "posix":
                marker = root / "orphan-ran"
                child_code = "import time; time.sleep(0.5); open(%r, 'w').close()" % str(marker)
                parent_code = (
                    "import subprocess,sys,time; "
                    "child=subprocess.Popen([sys.executable,'-c',%r]); time.sleep(10)"
                    % child_code)
                with self.assertRaisesRegex(ValueError, "0.1 second limit"):
                    portable_launcher.run_bounded_process(
                        [sys.executable, "-c", parent_code], root, env, 0.1, 1024, 1024)
                time.sleep(0.6)
                self.assertFalse(marker.exists(), "timeout left the child process alive")
            with subprocess.Popen([sys.executable, "-c", "pass"],
                                  start_new_session=(os.name == "posix")) as child:
                child.wait(timeout=3)
                portable_launcher.terminate_process_group(child)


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
