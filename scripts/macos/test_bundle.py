import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("bundle", Path(__file__).with_name("bundle.py"))
bundle = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bundle)


class BundleTests(unittest.TestCase):
    def test_identity_is_version_independent(self):
        a = bundle.info("0.5.0", "20261120.1")
        b = bundle.info("0.5.1", "20261120.2")
        for key in ("CFBundleIdentifier", "CFBundleExecutable", "CFBundlePackageType"):
            self.assertEqual(a[key], b[key])
        self.assertNotEqual(bundle.BUNDLE_ID, bundle.AGENT_ID)

    def test_executable_names_do_not_collide_on_default_macos_filesystem(self):
        self.assertNotEqual(bundle.COMPANION_EXECUTABLE.casefold(),
                            bundle.DAEMON_EXECUTABLE.casefold())

    def test_versions_are_validated(self):
        for version, build in (("latest", "1"), ("0.5", "../1"), ("0.5", "1.2.3.4")):
            with self.assertRaises(ValueError):
                bundle.info(version, build)

    def test_dependency_parser_preserves_spaces(self):
        self.assertEqual(bundle.dependencies(
            "/some/app:\n\t/nix/store/library with spaces.dylib "
            "(compatibility version 1.0.0, current version 1.0.0)\n"),
            ["/nix/store/library with spaces.dylib"])

    def test_system_libraries_only(self):
        self.assertTrue(bundle.system_library("/usr/lib/libSystem.B.dylib"))
        self.assertFalse(bundle.system_library("/usr/local/lib/libx.dylib"))
        self.assertFalse(bundle.system_library("/nix/store/libx.dylib"))

    def test_existing_output_is_never_overwritten(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "binary"
            binary.write_bytes(b"not executed")
            output = root / "Beckon.app"
            output.mkdir()
            marker = output / "keep"
            marker.write_text("existing installation")
            with self.assertRaises(ValueError):
                bundle.stage(binary, binary, output, "0.5.0", "1")
            self.assertEqual(marker.read_text(), "existing installation")

    def assert_unsafe_staging_output(self, binary, output):
        # No unsafe path may reach a write, even while these tests are RED.
        with patch.object(Path, "mkdir", side_effect=AssertionError("unsafe write attempted")) as mkdir:
            with patch.object(bundle, "run", side_effect=AssertionError("unexpected tool call")) as tool:
                with self.assertRaisesRegex(ValueError, "staging"):
                    bundle.stage(binary, binary, output, "0.5.0", "1")
            tool.assert_not_called()
        mkdir.assert_not_called()

    def test_rejects_app_ancestors_in_lexical_and_canonical_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "binary"
            binary.write_bytes(b"not executed")
            existing = root / "Existing.app"
            resources = existing / "Contents/Resources"
            resources.mkdir(parents=True)
            marker = resources / "keep"
            marker.write_bytes(b"existing bundle")
            alias = root / "alias"
            alias.symlink_to(resources, target_is_directory=True)
            escape = resources / "escape"
            escape.symlink_to(root, target_is_directory=True)
            for output in (
                resources / "New.app",
                alias / "New.app",
                escape / "New.app",
                existing / "../New.app",
                root / "Existing.APP/Contents/New.app",
                root / "Future.app/Contents/New.app",
            ):
                with self.subTest(output=output):
                    self.assert_unsafe_staging_output(binary, output)
            self.assertEqual(marker.read_bytes(), b"existing bundle")
            self.assertEqual(set(resources.iterdir()), {marker, escape})
            self.assertFalse((root / "New.app").exists())

    def test_rejects_live_installation_locations_before_writing(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "binary"
            binary.write_bytes(b"not executed")
            for parent in (
                Path("/Applications"),
                Path("/applications/Utilities"),
                Path("/System"),
                Path("/System/Applications"),
                Path("/system/Other"),
                Path("/Library"),
                Path("/library/Other"),
                Path("/Network/Applications"),
                Path("/Users/another-user/Applications"),
                Path("/Volumes/Other/Applications"),
                Path("/nix/store"),
                Path.home() / "Applications",
                Path.home() / "Library",
                root / "Applications",
            ):
                with self.subTest(parent=parent):
                    self.assert_unsafe_staging_output(binary, parent / "BeckonSafetyTest.app")

    def test_rejects_symlink_aliases_of_live_installation_locations(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "binary"
            binary.write_bytes(b"not executed")
            for index, destination in enumerate((
                Path("/Applications"), Path("/System"), Path("/Library"),
                Path("/nix/store"), Path.home() / "Library",
            )):
                alias = root / f"alias-{index}"
                alias.symlink_to(destination, target_is_directory=True)
                with self.subTest(destination=destination):
                    self.assert_unsafe_staging_output(binary, alias / "BeckonSafetyTest.app")
            # An Applications path cannot escape the lexical policy via symlink.
            applications = root / "Applications"
            applications.symlink_to(root, target_is_directory=True)
            self.assert_unsafe_staging_output(binary, applications / "New.app")

    def test_rejects_dangling_output_symlink_before_writing(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "binary"
            binary.write_bytes(b"not executed")
            output = root / "New.app"
            output.symlink_to(root / "missing", target_is_directory=True)
            self.assert_unsafe_staging_output(binary, output)
            self.assertTrue(output.is_symlink())
            self.assertFalse((root / "missing").exists())

    def test_allows_ordinary_temporary_staging_and_safe_symlink_alias(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "binary"
            binary.write_bytes(b"not executed")
            target = root / "build"
            target.mkdir()
            alias = root / "staging-alias"
            alias.symlink_to(target, target_is_directory=True)
            for output in (
                root / "New.app",
                root / "Applications-copy/New.app",
                root / "Library/New.app",
                alias / "New.app",
            ):
                with self.subTest(output=output):
                    with patch.object(bundle, "run", return_value=(
                        "image:\n\t/usr/lib/libSystem.B.dylib "
                        "(compatibility version 1.0.0, current version 1.0.0)\n"
                        "\t/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit "
                        "(compatibility version 1.0.0, current version 1.0.0)\n"
                    )):
                        receipt = bundle.stage(binary, binary, output, "0.5.0", "1")
                    self.assertTrue((output / "Contents/MacOS/beckon").is_file())
                    self.assertEqual(receipt["bundled_libraries"], {})
                    self.assertFalse(receipt["installed"])

    def test_rejects_system_path_traversal_during_dependency_inspection(self):
        for dependency in (
            "/usr/lib/../../private/tmp/not-system.dylib",
            "/System/Library/../../private/tmp/not-system.dylib",
            "/usr/lib/subdirectory/../libSystem.B.dylib",
        ):
            with self.subTest(dependency=dependency), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                binary = root / "binary"
                binary.write_bytes(b"not executed")
                with patch.object(bundle, "run", return_value=(
                    f"image:\n\t{dependency} "
                    "(compatibility version 1.0.0, current version 1.0.0)\n"
                )) as tool:
                    with self.assertRaisesRegex(ValueError, "traversal"):
                        bundle.stage(binary, binary, root / "New.app", "0.5.0", "1")
                self.assertEqual(len(tool.call_args_list), 1)
                self.assertEqual(tool.call_args.args[0], "/usr/bin/otool")

    def test_rejects_system_path_traversal_during_final_validation(self):
        for dependency in (
            "/usr/lib/../../private/tmp/not-system.dylib",
            "/System/Library/../../private/tmp/not-system.dylib",
        ):
            with self.subTest(dependency=dependency), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                binary = root / "binary"
                binary.write_bytes(b"not executed")
                inspections = 0

                def tool(*args):
                    nonlocal inspections
                    self.assertEqual(args[0], "/usr/bin/otool")
                    inspections += 1
                    reference = "/usr/lib/libSystem.B.dylib" if inspections <= 2 else dependency
                    return (f"image:\n\t{reference} "
                            "(compatibility version 1.0.0, current version 1.0.0)\n")

                with patch.object(bundle, "run", side_effect=tool):
                    with self.assertRaisesRegex(ValueError, "traversal"):
                        bundle.stage(binary, binary, root / "New.app", "0.5.0", "1")
                self.assertEqual(inspections, 3)

    def test_stage_bundles_and_rewrites_nix_library(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            daemon, companion, library = (root / name for name in ("daemon", "ui", "libtest.dylib"))
            for binary in (daemon, companion, library):
                binary.write_bytes(binary.name.encode())
            output = root / "Beckon.app"
            references = {}
            calls = []

            def tool(*args):
                calls.append(args)
                image = Path(args[-1])
                if args[0] == "/usr/bin/otool":
                    refs = references.setdefault(str(image), (
                        [str(library)] if image.name == "beckon"
                        else ["@rpath/libtest.dylib"] if image.name == "libtest.dylib"
                        else ["/usr/lib/libSystem.B.dylib"]))
                    return str(image) + ":\n" + "".join(
                        f"\t{ref} (compatibility version 1.0.0, current version 1.0.0)\n"
                        for ref in refs)
                if args[1] == "-change":
                    references[str(image)] = [args[3]]
                return ""

            with patch.object(bundle, "run", side_effect=tool):
                receipt = bundle.stage(daemon, companion, output, "0.5.0", "1")
            self.assertTrue((output / "Contents/Frameworks/libtest.dylib").is_file())
            self.assertIn(("/usr/bin/install_name_tool", "-change", str(library),
                           "@loader_path/../Frameworks/libtest.dylib",
                           str(output / "Contents/MacOS/beckon")), calls)
            self.assertFalse(receipt["installed"])
            self.assertFalse(receipt["launched"])
            self.assertEqual(daemon.read_bytes(), b"daemon")

    def test_unresolved_rpath_fails_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "binary"
            binary.write_bytes(b"input")
            with patch.object(bundle, "run", return_value=(
                "image:\n\t@rpath/missing.dylib "
                "(compatibility version 1.0.0, current version 1.0.0)\n")):
                with self.assertRaisesRegex(ValueError, "unresolved dependency"):
                    bundle.stage(binary, binary, root / "Beckon.app", "0.5.0", "1")

    def test_signs_leaves_before_bundle_and_only_verifies_deep(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Beckon.app"
            frameworks = app / "Contents/Frameworks"
            frameworks.mkdir(parents=True)
            (frameworks / "library.dylib").write_bytes(b"fixture")
            with patch.object(bundle, "run", return_value="") as run:
                bundle.sign(app, "fixture-identity")
            calls = [call.args for call in run.call_args_list]
            self.assertEqual(calls[0][-1], str(frameworks / "library.dylib"))
            self.assertIn(bundle.AGENT_ID, calls[1])
            self.assertEqual(calls[2][-1], str(app))
            self.assertNotIn("--deep", calls[2])
            self.assertIn("--verify", calls[3])


if __name__ == "__main__":
    unittest.main()
