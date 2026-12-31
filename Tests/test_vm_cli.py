import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from Scripts import vm_cli, vm_setup, vm_run


class VMSetupTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        home = patch.object(Path, "home", return_value=self.root)
        home.start()
        self.addCleanup(home.stop)
        tools = patch.object(vm_setup, "tart_path", return_value=None)
        tools.start()
        self.addCleanup(tools.stop)
        (self.root / "Kept images").mkdir(parents=True)
        vm_setup.choose_library(self.root / "Kept images")
        self.folder = vm_setup.default_image()

    def image(self):
        self.folder.mkdir(parents=True)
        for path in ("config.json", "nvram.bin", "disk.dmg"):
            file = self.folder / path
            file.write_text(json.dumps({"version": 1, "arch": "arm64", "os": "darwin"}))
            file.chmod(0o400)

    def test_status_is_read_only_even_without_dependencies(self):
        with patch.object(subprocess, "run") as run, contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(vm_cli.main(["status"]), 0)
        status = json.loads(out.getvalue())
        self.assertEqual(status["templateBytes"], 0)
        self.assertIsNone(status["tart"])
        self.assertEqual(status["folder"], str(self.root / "Kept images"))
        self.assertEqual(list((self.root / "Kept images").iterdir()), [])
        run.assert_not_called()

    def test_no_folder_is_assumed_for_images(self):
        for gone in (vm_setup.folder_file().unlink, lambda: vm_setup.save(vm_setup.folder_file(), str(self.root / "unplugged"))):
            gone()
            self.assertIsNone(vm_setup.library())
            self.assertEqual(vm_setup.images(), [])
            state = vm_setup.status()
            self.assertEqual((state["folder"], state["template"], state["templateBytes"], state["otherTemplates"]), (None, None, 0, []))
            for ask in (vm_setup.selected_image, vm_setup.install_template, lambda: vm_setup.add_image(self.root / "a")):
                with self.assertRaisesRegex(ValueError, "Choose a folder for VM images first"):
                    ask()
        self.assertFalse((self.root / "unplugged").exists())
        self.assertFalse((self.root / "Documents").exists())
        with self.assertRaises(ValueError):
            vm_setup.choose_library(self.root / "unplugged")
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(vm_cli.main(["folder", str(self.root / "Kept images")]), 0)
        self.assertEqual(out.getvalue().strip(), str(self.root / "Kept images"))
        self.assertEqual(vm_setup.library(), self.root / "Kept images")

    def test_progress_only_comes_from_the_active_installer(self):
        folder = vm_setup.tools().parent
        folder.mkdir(parents=True, exist_ok=True)
        lock = folder / "setup.lock"
        lock.write_bytes(b"unrelated\n30%\n48%\ninvalid 501%\n")
        self.assertIsNone(vm_setup.download_percent())
        with lock.open("rb") as stream:
            vm_setup.fcntl.flock(stream, vm_setup.fcntl.LOCK_EX)
            self.assertEqual(vm_setup.download_percent(), 48)
        self.assertIsNone(vm_setup.download_percent())

    def test_existing_template_is_detected_and_never_overwritten(self):
        self.image()
        self.assertGreater(vm_setup.status(self.folder)["templateBytes"], 0)
        with patch.object(vm_setup.image, "pull") as pull, self.assertRaises(FileExistsError):
            vm_setup.install_template()
        pull.assert_not_called()

    def test_previous_template_name_is_reused_without_moving_or_downloading(self):
        self.image()
        legacy = self.folder.with_name(vm_setup.image.LEGACY_NAME)
        self.folder.rename(legacy)
        self.assertEqual(vm_setup.default_image(), legacy)
        with self.assertRaises(FileExistsError):
            vm_setup.install_template()
        self.assertFalse(self.folder.exists())

    def test_only_read_only_named_templates_in_the_library_are_offered(self):
        self.image()
        library = self.folder.parent
        self.folder.rename(library / "iOS Tests.nosync")
        self.image()
        self.folder.rename(library / ".preparing.nosync")
        self.image()
        self.folder.rename(library / "in-use.nosync")
        (library / "in-use.nosync/disk.dmg").chmod(0o600)
        (library / "link.nosync").symlink_to(library / "iOS Tests.nosync")
        status = vm_setup.status(self.folder)
        self.assertIs(status["agentDesktop"], True)
        self.assertEqual(status["templateBytes"], 0)
        self.assertEqual(status["otherTemplates"], ["iOS Tests.nosync"])
        self.image()
        self.assertEqual(vm_setup.status(self.folder)["otherTemplates"], ["iOS Tests.nosync"])

    def tart_mac(self, name="ventura"):
        source = self.root / "vms" / name
        source.mkdir(parents=True)
        for part in ("config.json", "nvram.bin", "disk.img"):
            (source / part).write_text(json.dumps({"version": 1, "arch": "arm64", "os": "darwin"}))
        return source

    def test_added_image_is_a_read_only_clone_and_can_be_chosen(self):
        source = self.tart_mac()
        before = (source / "disk.img").stat().st_mode
        self.assertEqual(vm_setup.add_image(source), "ventura.nosync")
        # With no standard image, the first one added runs the macOS tests.
        added, = vm_setup.images()
        self.assertIsNone(added["xcode"])
        self.assertGreater(added["added"], 0)
        self.assertEqual((added["name"], added["mac"], added["ios"]), ("ventura.nosync", True, False))
        self.assertEqual((source / "disk.img").stat().st_mode, before)
        self.assertEqual((Path(added["path"]) / "disk.img").stat().st_mode & 0o777, 0o400)
        self.image()
        vm_setup.select_image(self.folder.name)
        self.assertEqual([(item["name"], item["mac"]) for item in vm_setup.images()],
                         [(self.folder.name, True), ("ventura.nosync", False)])
        with self.assertRaisesRegex(ValueError, "No image named"):
            vm_setup.select_image("../ventura.nosync")
        vm_setup.select_image("ventura.nosync")
        self.assertEqual(vm_setup.selected_image().name, "ventura.nosync")
        # A deleted choice falls back to the standard image.
        (self.folder.parent / "ventura.nosync").rename(self.root / "gone")
        self.assertEqual(vm_setup.selected_image(), self.folder)

    def test_unsuitable_images_are_not_added(self):
        source = self.tart_mac()
        vm_setup.add_image(source)
        with self.assertRaisesRegex(FileExistsError, "already"):
            vm_setup.add_image(source)
        saved = self.tart_mac("saved")
        (saved / "state.vzvmsave").touch()
        linux = self.tart_mac("linux")
        (linux / "config.json").write_text(json.dumps({"version": 1, "arch": "arm64", "os": "linux"}))
        link = self.root / "link"
        link.symlink_to(source)
        for folder in (saved, linux, link, self.root, self.root / "missing"):
            with self.assertRaises(ValueError):
                vm_setup.add_image(folder)
        self.assertEqual([path.name for path in self.folder.parent.iterdir()], ["ventura.nosync"])

    def test_required_check_fails_when_setup_is_missing(self):
        with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(ValueError):
            vm_cli.main(["status", "--require-ready"])

    def test_bad_storage_is_not_ready_and_blocks_install(self):
        self.image()
        disk = self.folder / "disk.dmg"
        disk.chmod(0o600)
        self.assertIn("read-only", vm_setup.status(self.folder)["issue"])
        disk.unlink()
        disk.symlink_to(self.folder / "config.json")
        self.assertTrue(vm_setup.status(self.folder)["issue"])
        with self.assertRaises(FileExistsError):
            vm_setup.install_template()

    def test_corrupt_release_never_reaches_extraction(self):
        def download(args, **kwargs):
            Path(args[-2]).write_bytes(b"modified")
        with patch.object(subprocess, "run", side_effect=download) as run, \
                patch.object(vm_setup, "TART_BYTES", len(b"modified")), self.assertRaises(ValueError):
            vm_setup.install_tart()
        run.assert_called_once()
        self.assertFalse(vm_setup.tools().exists())

    def test_tart_installer_preserves_existing_tools(self):
        vm_setup.tools().mkdir(parents=True)
        with patch.object(subprocess, "run") as run, self.assertRaises(FileExistsError):
            vm_setup.install_tart()
        run.assert_not_called()

    def test_template_install_requires_free_space_and_requests_compaction(self):
        with patch.object(vm_setup, "configure_tart"), patch.object(vm_setup, "status", return_value={"supported": True}), \
                patch.object(vm_setup.image, "pull") as pull, patch.object(vm_setup.shutil, "disk_usage") as usage:
            usage.return_value.free = 10
            with self.assertRaisesRegex(ValueError, "135 GB"):
                vm_setup.install_template()
            pull.assert_not_called()
            usage.return_value.free = vm_setup.REQUIRED_FREE
            vm_setup.install_template()
            pull.assert_called_once_with(self.folder.parent, self.folder, ui_only=True, compact="fast", progress=None)


class VMRunTests(unittest.TestCase):
    def test_worktree_includes_edits_and_untracked_files_excluding_ignored_and_deleted(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            subprocess.run(["/usr/bin/git", "init", "-q"], cwd=root, check=True)
            (root / ".gitignore").write_text(".secret\n")
            (root / "gone").touch()
            (root / "script").write_text("first")
            subprocess.run(["/usr/bin/git", "add", "."], cwd=root, check=True)
            (root / "script").write_text("edited")
            (root / "script").chmod(0o755)
            (root / "gone").unlink()
            (root / "alias").symlink_to("script")
            (root / ".secret").write_text("never send me")
            (root / "new file").write_text("fresh")
            stream = io.BytesIO()
            vm_run.pack_source(stream, root)
            stream.seek(0)
            with tarfile.open(fileobj=stream) as archive:
                self.assertEqual(set(archive.getnames()), {".gitignore", "alias", "script", "new file"})
                self.assertEqual(archive.extractfile("script").read(), b"edited")
                self.assertEqual(archive.getmember("script").mode, 0o755)
                self.assertTrue(archive.getmember("alias").issym())
            (root / "leak").symlink_to("../unrelated")
            with self.assertRaisesRegex(ValueError, "leaves the project"):
                vm_run.pack_source(io.BytesIO(), root)

    def test_chunked_transfer_checks_integrity_before_guest_command(self):
        data = b"a" * (8 << 20)
        sha = hashlib.sha256(data).hexdigest()
        with patch.object(subprocess, "run") as run, patch.object(subprocess, "check_output", return_value=sha):
            vm_run.transfer("private", io.BytesIO(data))
            self.assertEqual(run.call_count, 3)
            self.assertEqual(b"".join(call.kwargs["input"] for call in run.call_args_list), data)
        with patch.object(subprocess, "run") as run, patch.object(subprocess, "check_output", return_value="wrong"), self.assertRaises(ValueError):
            vm_run.run_guest("private", io.BytesIO(b"files"), ["should never run"], "", 4)
        self.assertEqual(run.call_count, 1)

    def test_guest_run_preserves_arguments_and_collects_failed_results(self):
        script = 'echo "one two"; exit 65'
        with patch.object(vm_run, "transfer"), patch.object(subprocess, "run") as run, \
                patch.object(subprocess, "check_output", return_value="65\nresult\n"), \
                patch.object(vm_run.probe, "receive_result") as receive, \
                tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)):
            code = vm_run.run_guest("clone", io.BytesIO(), ["/bin/zsh", "-fc", script], "", 30)
        self.assertEqual(code, 65)
        self.assertEqual(run.call_args.args[0][:3], ["tart", "exec", "clone"])
        self.assertEqual(run.call_args.args[0][-3:], ["/bin/zsh", "-fc", script])
        receive.assert_called_once()

    def test_exported_products_cannot_pass_with_empty_or_contradictory_results(self):
        with patch.object(subprocess, "check_output") as report, contextlib.redirect_stdout(io.StringIO()):
            for counts in ({}, {"passedTests": 0, "failedTests": 0}, {"passedTests": 1, "failedTests": 1}):
                report.return_value = json.dumps(counts)
                with self.assertRaisesRegex(ValueError, "selected test identifiers"):
                    vm_run.confirm_tests(Path("Tests.xcresult"))
            report.return_value = json.dumps({"passedTests": 2, "failedTests": 0})
            vm_run.confirm_tests(Path("Tests.xcresult"))
            self.assertEqual(report.call_args.args[0][:2], ["/usr/bin/xcrun", "xcresulttool"])

    def test_bridge_reports_only_completed_guest_runs(self):
        with patch.object(vm_cli.threading, "Thread"), patch.object(vm_run, "run", return_value=65) as run, \
                patch.object(vm_setup, "selected_image", return_value=Path("/vm")), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            code = vm_cli.main(["_worker", "3", "run", "--report", "--", "/bin/zsh", "-fc", "swift test"])
        self.assertEqual(code, 0)
        self.assertEqual(run.call_args.args[1], ["/bin/zsh", "-fc", "swift test"])
        self.assertEqual(output.getvalue().strip(), "65")
        with patch.object(vm_cli.threading, "Thread"), patch.object(vm_run, "run", side_effect=RuntimeError("no guest")), \
                patch.object(vm_setup, "selected_image", return_value=Path("/vm")), \
                contextlib.redirect_stdout(io.StringIO()) as output, self.assertRaisesRegex(RuntimeError, "no guest"):
            vm_cli.main(["_worker", "3", "run", "--report", "--", "false"])
        self.assertEqual(output.getvalue(), "")


@unittest.skipUnless(os.environ.get("MBT_TEST_IOS_CLI"), "Requires the prepared iOS template")
class LiveMobileTests(unittest.TestCase):
    def test_build_and_test_mobile_probe_entirely_in_the_guest(self):
        cli = Path(os.environ["MBT_TEST_IOS_CLI"])
        self.assertTrue(cli.is_absolute() and cli.is_file())
        image = vm_setup.default_image().with_name("iOS.nosync")
        sample = Path(__file__).resolve().parents[1] / "Examples/Probe"
        with tempfile.TemporaryDirectory() as root:
            subprocess.run(["/usr/bin/git", "init", "-q"], cwd=root, check=True)
            for name in ["App/Probe.swift", "UITests/ProbeTests.swift", "DesktopProbe.xcodeproj/project.pbxproj",
                         "DesktopProbe.xcodeproj/xcshareddata/xcschemes/MobileProbe.xcscheme"]:
                path = Path(root) / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes((sample / name).read_bytes())
            # Exercise the same command path as a project automation. The
            # test host never builds, resolves a device or launches an app.
            command = '''
                set -eu
                test "$MBT_VM" = 1
                test "$(/usr/sbin/sysctl -n kern.hv_vmm_present)" = 1
                /usr/bin/xcodebuild test -project DesktopProbe.xcodeproj -scheme MobileProbe \
                    -destination "platform=iOS Simulator,name=iPhone 18 Pro" -parallel-testing-enabled NO \
                    -derivedDataPath "$PWD/GuestBuild" -resultBundlePath "$MBT_TEST_RESULTS"
            '''
            run = subprocess.run([cli, "vm", "run", "--image", image, "--timeout", "1800",
                                  "--report", "--", "/bin/zsh", "-fc", command], cwd=root, text=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(run.returncode, 0, run.stderr[-2000:] + run.stdout[-2000:])
            self.assertEqual(run.stdout.rstrip().rsplit("\n", 1)[-1], "0", run.stdout[-4000:])
            self.assertRegex(run.stdout, r"Executed 1 test, with 0 failures")
            paths = [Path(line[7:]) for line in run.stdout.splitlines() if line.startswith("Result ")]
            self.assertEqual(len(paths), 1, run.stdout[-2000:])
            self.assertEqual(paths[0].name, "Tests.xcresult")
            vm_run.confirm_tests(paths[0])
            print("Result", paths[0])
            self.assertFalse((Path(root) / "GuestBuild").exists())


if __name__ == "__main__":
    unittest.main()
