import io
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from Scripts import vm_probe as probe


class ProbeTests(unittest.TestCase):
    def test_offline_guest_packets_are_discarded_without_receiving_a_reply(self):
        with probe.offline_network() as fd:
            with socket.fromfd(fd, socket.AF_UNIX, socket.SOCK_DGRAM) as nic:
                for _ in range(64):
                    self.assertEqual(nic.send(b"x" * 1024), 1024)
                self.assertEqual(select.select([nic], [], [], 0.05)[0], [])
        with self.assertRaises(OSError):
            os.fstat(fd)

    def test_library_image_is_cloned_in_a_private_tart_home(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, TART_HOME="existing"):
            folder = Path(directory)
            files = {"config.json", "disk.img", "nvram.bin"}
            for name in files | {"manifest.json", "unrelated"}:
                (folder / name).write_bytes(b"base")
                (folder / name).chmod(0o400)
            with self.assertRaisesRegex(RuntimeError, "shutdown"):
                with probe.local_image(folder) as name:
                    home = Path(os.environ["TART_HOME"])
                    stage = home / "vms" / name
                    self.assertEqual({f.name for f in stage.iterdir()}, files)
                    (stage / "disk.img").write_bytes(b"guest changes")
                    raise RuntimeError("shutdown")
            self.assertEqual((folder / "disk.img").read_bytes(), b"base")
            self.assertEqual(os.environ["TART_HOME"], "existing")
            self.assertFalse(home.exists())

    def test_library_image_rejects_suspended_or_linked_storage(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / "config.json").write_bytes(b"base")
            (folder / "disk.img").symlink_to("config.json")
            with self.assertRaises(OSError), probe.local_image(folder):
                self.fail("Should not use a linked disk")
            for name in ("state.vzvmsave", "overlay.asif"):
                (folder / name).touch()
                with self.assertRaises(ValueError), probe.local_image(folder):
                    self.fail("Should not start a suspended or layered image")
                (folder / name).unlink()

    def test_low_memory_serializes_vm_jobs_across_processes(self):
        child = (
            "from Scripts.vm_probe import vm_slot\n"
            "import sys\n"
            "with vm_slot(sys.argv[1] == 'True'):\n"
            "    print('acquired', flush=True)\n"
        )
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, HOME=home):
            for first, second in [(False, False), (True, True), (True, False), (False, True)]:
                with self.subTest(first=first, second=second):
                    with probe.vm_slot(first):
                        job = subprocess.Popen([sys.executable, "-B", "-c", child, str(second)],
                                               cwd=probe.ROOT, stdout=subprocess.PIPE, text=True)
                        try:
                            self.assertTrue(select.select([job.stdout], [], [], 5)[0])
                            message = job.stdout.readline().strip()
                            if first or second:
                                self.assertIn("Waiting", message)
                                self.assertIsNone(job.poll())
                            else:
                                self.assertEqual(message, "acquired")
                        except BaseException:
                            job.kill()
                            job.communicate()
                            raise
                    output, _ = job.communicate(timeout=5)
                    self.assertEqual(job.returncode, 0)
                    if first or second:
                        self.assertEqual(output.strip(), "acquired")

    def test_base_must_be_local_and_stopped(self):
        with patch.object(probe.sp, "check_output") as output:
            for name in ["ghcr.io/example/macos:latest", "--help", ""]:
                with self.assertRaises(ValueError):
                    probe.require_local_base(name)
            output.assert_not_called()
            for state, system in [("running", "darwin"), ("suspended", "darwin"), ("stopped", "linux")]:
                output.side_effect = ["base\n", json.dumps({"State": state, "OS": system})]
                with self.assertRaises(ValueError):
                    probe.require_local_base("base")

    def test_clone_failure_cannot_delete_an_existing_machine(self):
        with patch.object(probe.sp, "run", side_effect=subprocess.CalledProcessError(1, "clone")) as run:
            with self.assertRaises(subprocess.CalledProcessError), probe.guest("base"):
                self.fail("Unexpected boot")
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.args[0][1:3], ["clone", "base"])

    def test_login_failure_stops_and_removes_only_the_clone(self):
        with patch.object(probe.sp, "run") as run, patch.object(probe.sp, "Popen") as start, \
                patch.object(probe, "wait_for_desktop", side_effect=RuntimeError("no desktop")):
            start.return_value.poll.return_value = None
            with self.assertRaisesRegex(RuntimeError, "no desktop"), probe.guest("base"):
                self.fail("Unexpected guest access")
            name = run.call_args_list[0].args[0][-1]
            self.assertNotEqual(name, "base")
            cmd = start.call_args.args[0]
            self.assertEqual(cmd[:3], ["tart", "run", name])
            self.assertTrue({"--no-graphics", "--no-clipboard", "--net-fd"}.issubset(cmd))
            self.assertNotIn("--dir", cmd)
            start.return_value.send_signal.assert_called_once()
            self.assertEqual(run.call_args.args[0], ["tart", "delete", name])

    def test_vm_window_shows_only_the_clone_and_keeps_sharing_off(self):
        with patch.object(probe.sp, "run") as run, patch.object(probe.sp, "Popen") as start, \
                patch.object(probe, "wait_for_desktop"):
            with probe.guest("base", window=True, cpus=4, display="1440x900px@80") as name:
                cmd = start.call_args.args[0]
                self.assertNotEqual(name, "base")
                self.assertEqual(run.call_args.args[0], ["tart", "set", name, "--cpu", "4", "--memory",
                                                        "4096", "--display", "1440x900px@80"])
                self.assertEqual(cmd[:3], ["tart", "run", name])
                self.assertIn("--graphics", cmd)
                self.assertNotIn("--no-graphics", cmd)
                self.assertTrue({"--no-clipboard", "--no-audio", "--no-usb-accessories", "--net-fd"}.issubset(cmd))
                self.assertNotIn("--dir", cmd)

    def test_ui_command_only_sent_to_guest_and_zero_tests_rejected(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(probe.sp, "run") as run, \
                patch.object(probe, "receive_result"), patch.object(probe.sp, "check_output") as output:
            output.side_effect = ["Xcode 27.3", '{"passedTests":0,"failedTests":0}']
            with self.assertRaisesRegex(RuntimeError, "exactly one"):
                probe.run_test("clone", Path(tmp), False)
            commands = [call.args[0] for call in run.call_args_list]
            self.assertEqual(commands[0][0], "/usr/bin/tar")
            self.assertEqual(commands[1][:4], ["tart", "exec", "-i", "clone"])
            self.assertIn("test-without-building", commands[1][6])
            self.assertEqual(len(commands), 2)

    def test_guest_build_sends_only_the_mac_sample_and_uses_no_host_signing(self):
        def in_guest(command, *, stdin, timeout):
            self.assertEqual(command[:4], ["tart", "exec", "-i", "clone"])
            self.assertEqual(command[-2:], ["", "source"])
            self.assertIn("kern.hv_vmm_present", command[6])
            self.assertIn("CODE_SIGN_IDENTITY=-", command[6])
            self.assertIn("DEVELOPMENT_TEAM=", command[6])
            self.assertIn("platform=macOS,arch=arm64", command[6])
            with tarfile.open(fileobj=stdin, mode="r:gz") as archive:
                self.assertEqual(set(archive.getnames()), {
                    "App/Probe.swift", "UITests/ProbeTests.swift",
                    "DesktopProbe.xcodeproj/project.pbxproj",
                    "DesktopProbe.xcodeproj/xcshareddata/xcschemes/DesktopProbe.xcscheme",
                })
                self.assertTrue(all(item.isfile() and item.size > 0 for item in archive))
            return subprocess.CompletedProcess(command, 0)

        with tempfile.TemporaryDirectory() as tmp, patch.object(probe.sp, "run", side_effect=in_guest) as run, \
                patch.object(probe, "receive_result"), patch.object(probe.sp, "check_output") as output:
            output.return_value = '{"passedTests":1,"failedTests":0}'
            probe.run_test("clone", Path(tmp), False, build_in_guest=True)
            self.assertEqual(run.call_count, 1)
            self.assertEqual(output.call_count, 1)
            self.assertEqual(output.call_args.args[0][:2], ["/usr/bin/xcrun", "xcresulttool"])

    def test_guest_sources_reject_links(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(probe, "ROOT", Path(tmp).resolve()):
            app = probe.ROOT / "Examples/Probe/App"
            app.mkdir(parents=True)
            (probe.ROOT / "secret").write_text("private")
            (app / "Probe.swift").symlink_to(probe.ROOT / "secret")
            with self.assertRaisesRegex(ValueError, "Unexpected link"):
                probe.pack_sources(io.BytesIO())

    def test_guest_build_requires_an_image_and_cannot_share_xcode(self):
        for args in [["--build-only"], ["--measure"], ["--base", "base", "--share-xcode"]]:
            with self.subTest(args=args), patch.object(sys, "argv", ["probe", "--build-in-guest", *args]), \
                    patch.object(sys, "stderr", io.StringIO()), self.assertRaises(SystemExit) as error:
                probe.main()
            self.assertEqual(error.exception.code, 2)

    def test_only_regular_result_files_are_imported(self):
        for name, kind in [("Data/log", tarfile.REGTYPE), ("../outside", tarfile.REGTYPE),
                           ("Data/link", tarfile.SYMTYPE), ("Data/link", tarfile.LNKTYPE)]:
            with tempfile.TemporaryDirectory() as tmp, io.BytesIO() as data:
                item = tarfile.TarInfo(probe.RESULT + "/" + name)
                item.type = kind
                item.linkname = "../../outside" if item.islnk() or item.issym() else ""
                item.size = 2 if item.isfile() else 0
                with tarfile.open(fileobj=data, mode="w") as archive:
                    archive.addfile(item, io.BytesIO(b"ok"))
                data.seek(0)
                with tarfile.open(fileobj=data) as archive:
                    if name == "Data/log":
                        probe.unpack_result(archive, Path(tmp))
                        self.assertEqual((Path(tmp) / item.name).read_bytes(), b"ok")
                    else:
                        with self.assertRaises(ValueError):
                            probe.unpack_result(archive, Path(tmp))
                        self.assertEqual(list(Path(tmp).iterdir()), [])


if __name__ == "__main__":
    unittest.main()
