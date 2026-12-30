"""No real simulator, LAN listener, Xcode GUI or persistent runner data."""
import concurrent.futures
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import uuid

from Scripts import network
import runner_devices as devices
import runner_jobs as jobs
import runner_host
import runner_wire as wire

PHONE = dict(project="Demo.xcodeproj", scheme="Demo", plan="", ios="iPhone 18 Pro", os="27.3")
MAC = dict(PHONE, ios="", os="")


def archive(entries):
    result = io.BytesIO()
    with tarfile.open(mode="w:gz", fileobj=result) as tar:
        for filename, body in entries.items():
            info = tarfile.TarInfo(filename)
            if isinstance(body, str):
                info.type, info.linkname = tarfile.SYMTYPE, body
                tar.addfile(info)
            else:
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
    result.seek(0)
    return result


class DeviceInventory:
    def __init__(self):
        self.existing = str(uuid.uuid4())
        self.names = {self.existing: "My personal phone"}
        self.calls = []

    def __call__(self, action, *args):
        self.calls.append((action, *args))
        if action == "list":
            return json.dumps(dict(
                devicetypes=[dict(name=PHONE["ios"], identifier="TestModel")],
                runtimes=[dict(identifier="com.apple.CoreSimulator.SimRuntime.iOS-27-3",
                               isAvailable=True, version="27.3")],
                devices=dict(runtime=[dict(udid=k, name=v) for k, v in self.names.items()])))
        if action == "create":
            udid = str(uuid.uuid4())
            self.names[udid] = args[0]
            return udid
        if action == "delete":
            self.names.pop(args[0])
        return ""


class SessionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.inventory = DeviceInventory()
        self.pool = devices.Devices(self.root, self.inventory)

    def test_fresh_id_exclusive_destination_and_recovery(self):
        with self.pool.destination(PHONE) as first:
            self.assertNotEqual(first, self.inventory.existing)
            args = jobs.xcode_arguments(PHONE, jobs.locations.Layout(self.root), first)
            self.assertIn("platform=iOS Simulator,id=" + first, args)
            self.assertNotIn(PHONE["ios"], args)
            self.assertEqual(args[args.index("-parallel-testing-enabled") + 1], "NO")
            for key in ("-clonedSourcePackagesDirPath", "-packageCachePath", "-derivedDataPath", "-resultBundlePath"):
                self.assertTrue(Path(args[args.index(key) + 1]).is_relative_to(self.root))
        with self.assertRaises(InterruptedError):
            with self.pool.destination(PHONE) as second:
                self.assertNotEqual(first, second)
                raise InterruptedError()
        # Power loss after allocation, before Xcode returns the ID.
        name = "TestRelay-" + str(uuid.uuid4())
        self.pool.remember(name, None)
        self.inventory.names[str(uuid.uuid4())] = name
        devices.Devices(self.root, self.inventory).cleanup()
        self.assertEqual(list(self.inventory.names), [self.inventory.existing])
        self.assertFalse(self.pool.marker.exists())

    def test_unavailable_runtime_never_selects_a_default(self):
        with self.assertRaises(ValueError):
            with self.pool.destination(dict(PHONE, os="26.1")):
                self.fail()
        self.assertFalse(self.pool.marker.exists())
        with self.assertRaises(ValueError):
            jobs.xcode_arguments(PHONE, jobs.locations.Layout(self.root), None)
        self.assertEqual(list(self.inventory.names), [self.inventory.existing])

    def test_renamed_or_ambiguous_device_never_deleted(self):
        with self.assertRaises(ValueError):
            with self.pool.destination(PHONE) as device:
                self.inventory.names[device] = "Renamed"
        self.assertIn(device, self.inventory.names)
        self.assertTrue(self.pool.marker.exists())
        with self.assertRaises(ValueError):
            with self.pool.destination(MAC):
                self.fail()

    def test_no_devices_touched_for_mac(self):
        with self.pool.destination(MAC) as device:
            self.assertIsNone(device)
        self.assertFalse(self.inventory.calls)

    def test_environment_and_clean_on_failure(self):
        seen = []
        def fail(args, root, env, cancelled):
            for key in ("TMPDIR", "HOME", "CLANG_MODULE_CACHE_PATH", "SWIFT_MODULECACHE_PATH"):
                self.assertTrue(Path(env[key]).is_relative_to(root))
            self.assertNotIn("SECRET_IN_TEST", env)
            self.assertTrue((root / "project" / "Demo.xcodeproj" / "project.pbxproj").is_file())
            seen.append(root)
            return 65, b"failure"
        with patch.dict(os.environ, SECRET_IN_TEST="no"), patch.object(jobs, "run_child", fail):
            for _ in range(2):
                code, output = jobs.run_job(PHONE, archive({"Demo.xcodeproj/project.pbxproj": b"data"}),
                                            io.BytesIO(), self.root, lambda: False, self.pool)
                self.assertEqual((code, output), (65, b"failure"))
                self.assertEqual(list(self.root.iterdir()), [])
        self.assertNotEqual(*seen)
        self.assertEqual(list(self.inventory.names), [self.inventory.existing])

    def test_vm_job_does_not_use_host_devices_or_fallback(self):
        def guest(args, root, env, cancelled, *, tart):
            self.assertTrue(tart)
            self.assertEqual(args[-2], "_guest")
            self.assertEqual(json.loads(args[-1]), PHONE)
            self.assertTrue((root / "snapshot.tar.gz").is_file())
            return 65, b"guest failure"
        with patch.object(jobs, "guest_image") as image, patch.object(jobs, "run_child", guest):
            result = jobs.run_job(PHONE, archive({"Demo.xcodeproj/project.pbxproj": b"data"}),
                                  io.BytesIO(), self.root, lambda: False, None, tart=True)
            image.assert_called_once_with(PHONE["ios"])
            self.assertEqual(result, (65, b"guest failure"))
        self.assertEqual(list(self.root.iterdir()), [])
        self.assertFalse(self.inventory.calls)

    def test_missing_template_stops_before_launch(self):
        with patch.object(jobs, "guest_image", side_effect=ValueError("no image")), \
                patch.object(jobs, "run_child") as child:
            with self.assertRaisesRegex(ValueError, "no image"):
                jobs.run_job(MAC, archive({"Demo.xcodeproj/project.pbxproj": b"data"}),
                             io.BytesIO(), self.root, lambda: False, None, tart=True)
            child.assert_not_called()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_guest_destinations(self):
        self.assertIn("platform=macOS", jobs.guest_command(MAC))
        args = jobs.guest_command(dict(PHONE, plan="UI checks"))
        self.assertIn("platform=iOS Simulator,name=iPhone 18 Pro,OS=27.3", args)
        self.assertIn("UI checks", args)
        self.assertIn("/private/tmp/testrelay-tests/Tests.xcresult", args)
        with self.assertRaises(ValueError):
            jobs.guest_command(dict(PHONE, ios="Phone,id=other"))

    def test_bad_archives(self):
        for entry in [{"../escape": b""}, {"/absolute": b""}, {"a": "../escape", "b": b"x"},
                      {"symlink": "dir", "symlink/file": b"x"}, {"a": "a", "b": b"x"}]:
            with tempfile.TemporaryDirectory(dir=self.root) as folder:
                with self.assertRaises((ValueError, RuntimeError, FileExistsError)):
                    jobs.unpack(archive(entry), Path(folder))
        with self.assertRaises(ValueError):
            jobs.unpack(archive({"Tests.xcresult/file": "x"}), self.root, result=True)

    def test_cancel_child(self):
        (self.root / "project").mkdir()
        start = time.monotonic()
        with self.assertRaises(InterruptedError):
            jobs.run_child(["/bin/sleep", "30"], self.root, {}, lambda: time.monotonic() - start > 0.2)
        self.assertLess(time.monotonic() - start, 3)

    def test_invalid_options(self):
        for bad in (dict(PHONE, project="/tmp/Demo.xcodeproj"), dict(PHONE, scheme="-help"),
                    dict(PHONE, injected="test"), dict(PHONE, project="../Demo.xcworkspace")):
            with self.assertRaises(ValueError):
                jobs.validate(bad)

    def test_no_tests_cannot_pass(self):
        with patch.object(sp, "check_output", return_value=b'{"result":"Passed","failedTests":0,"passedTests":0}'):
            with self.assertRaises(ValueError):
                jobs.check_summary(self.root, {})


class NetworkTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.root = Path(cls.tmp.name)
        wire.server_identity(cls.root)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def setUp(self):
        self.updates = []
        self.gate = threading.Event()
        self.entered = threading.Event()
        self.started = 0
        self.host = runner_host.Host(self.root, "127.0.0.1", self.updates.append, run=self.run_fixture)
        self.host.start()
        self.addCleanup(self.host.shutdown)
        self.addCleanup(self.gate.set)

    def run_fixture(self, job, source, output, parent, cancelled, pool):
        self.started += 1
        self.entered.set()
        with tempfile.TemporaryDirectory(prefix="job-", dir=parent):
            while not self.gate.wait(0.05):
                if cancelled():
                    raise InterruptedError("Cancelled.")
            return 65, b"Expected failure"

    def pair(self):
        self.host.command("invite")
        invitation = wire.invited(self.updates[-1]["invitation"])
        with wire.connect(invitation) as sock:
            wire.send(sock, action="pair", name="Test Mac", secret=invitation["secret"])
            reply = network.response(sock)
        return dict(invitation, id=reply["id"], token=reply["token"])

    def invoke(self, peer):
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=MAC, size=3)
            self.assertTrue(network.response(sock)["ready"])
            sock.sendall(b"job")
            response = network.response(sock)
            self.assertEqual(wire.read(sock, response["log"]), b"Expected failure")
            return response["code"]

    def wait_for(self, predicate):
        for _ in range(100):
            if predicate():
                return
            time.sleep(0.05)
        self.fail("Timed out waiting for the host")

    def test_pair_once_pin_and_revoke(self):
        peer = self.pair()
        with self.assertRaisesRegex(ValueError, "identity"):
            with wire.connect(dict(peer, pin="a" * 64)):
                self.fail()
        with wire.connect(peer) as sock:
            wire.send(sock, action="pair", name="Test", secret=peer["secret"])
            with self.assertRaisesRegex(ValueError, "expired"):
                network.response(sock)
        self.assertNotIn(peer["token"], (self.root / "clients.json").read_text())
        self.host.command("revoke", peer["id"])
        with self.assertRaisesRegex(ValueError, "denied"):
            self.invoke(peer)
        self.assertEqual(self.started, 0)

    def test_engine_mismatch_rejected_before_upload(self):
        peer = self.pair()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / MAC["project"]).mkdir()
            with patch.object(network.vm_run, "pack_source", side_effect=lambda out, _: out.write(b"job")), \
                    patch.object(wire, "copy_out") as upload:
                with self.assertRaisesRegex(ValueError, "No project sent"):
                    network.submit(peer, MAC, root, root, "tart")
                upload.assert_not_called()
        self.assertEqual(self.started, 0)

    def test_two_clients_run_serially(self):
        one, two = self.pair(), self.pair()
        with concurrent.futures.ThreadPoolExecutor() as executor:
            try:
                a = executor.submit(self.invoke, one)
                self.assertTrue(self.entered.wait(4))
                b = executor.submit(self.invoke, two)
                self.wait_for(lambda: len(self.host.active) == 2)
                self.assertEqual(self.started, 1)
                with self.assertRaisesRegex(ValueError, "busy"):
                    self.invoke(one)
            finally:
                self.gate.set()
            self.assertEqual([a.result(), b.result()], [65, 65])
        self.assertEqual(self.started, 2)
        self.assertEqual(list(self.host.sessions.iterdir()), [])

    def test_disconnect_cleans_up(self):
        peer = self.pair()
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=MAC, size=1)
            self.assertTrue(network.response(sock)["ready"])
            sock.sendall(b"x")
            self.assertTrue(self.entered.wait(4))
        self.wait_for(lambda: not self.host.active)
        self.assertEqual(list(self.host.sessions.iterdir()), [])

    def test_revoke_during_run_cancels(self):
        peer = self.pair()
        with concurrent.futures.ThreadPoolExecutor() as executor:
            f = executor.submit(self.invoke, peer)
            self.assertTrue(self.entered.wait(4))
            self.host.command("revoke", peer["id"])
            with self.assertRaisesRegex(ValueError, "Cancel"):
                f.result(timeout=4)
        self.assertFalse(self.host.active)
        self.assertEqual(list(self.host.sessions.iterdir()), [])


class LocationTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.journal = self.root / "pending-folders.json"
        self.folder = self.root / "Custom folder"
        self.folder.mkdir()
        self.keep = self.folder / "job-important"
        self.keep.mkdir()

    def test_defaults_cover_ci_outputs(self):
        with jobs.locations.session(self.folder, {}, self.journal) as layout:
            env = jobs.environment(layout)
            args = jobs.xcode_arguments(MAC, layout, None)
            for key in ("HOME", "TMPDIR", "TMP", "TEMP", "XDG_CACHE_HOME", "CARGO_HOME",
                        "CLANG_MODULE_CACHE_PATH", "SWIFT_MODULECACHE_PATH",
                        "TESTRELAY_EXPORTS", "TESTRELAY_ARCHIVES"):
                self.assertTrue(Path(env[key]).is_relative_to(layout.root))
                self.assertTrue(Path(env[key]).is_dir())
            for key in ("SYMROOT", "OBJROOT", "DSTROOT", "CCHROOT", "CACHE_ROOT", "SDK_STAT_CACHE_DIR",
                        "MODULE_CACHE_DIR", "COMPILATION_CACHE_CAS_PATH", "INDEX_DATA_STORE_DIR",
                        "SHARED_PRECOMPS_DIR"):
                self.assertIn(f"{key}={layout.settings()[key]}", args)
                self.assertTrue(layout.settings()[key].is_relative_to(layout.root))
            for option in ("-derivedDataPath", "-packageCachePath", "-clonedSourcePackagesDirPath",
                           "-resultBundlePath"):
                self.assertTrue(Path(args[args.index(option) + 1]).is_relative_to(layout.root))
        self.assertEqual(list(self.folder.iterdir()), [self.keep])

    def test_same_parent_and_failure_cleanup(self):
        overrides = dict(derived=self.folder, packages=self.folder, modules=self.folder)
        with self.assertRaises(InterruptedError):
            with jobs.locations.session(self.root, overrides, self.journal) as layout:
                self.assertEqual(layout.modules.parent, layout.derived.parent)
                self.assertEqual(layout.packages.parent, layout.derived.parent)
                self.assertTrue(layout.products.is_relative_to(layout.derived))
                self.assertTrue(layout.intermediates.is_relative_to(layout.derived))
                self.assertEqual(len(wire.load(self.journal)), 2)
                (layout.root / "data").write_text("transient")
                raise InterruptedError("test")
        self.assertEqual(list(self.folder.iterdir()), [self.keep])
        self.assertEqual(list(self.root.iterdir()), [self.folder])

    def test_recovery_checks_identity_before_deleting(self):
        moved = self.root / "renamed"
        with self.assertRaisesRegex(ValueError, "changed"):
            with jobs.locations.session(self.folder, {}, self.journal) as layout:
                path = layout.root
                path.rename(moved)
                path.mkdir()
                (path / "mine").write_text("keep")
        self.assertTrue(self.journal.exists())
        self.assertEqual((path / "mine").read_text(), "keep")
        path.rename(self.root / "replacement")
        moved.rename(path)
        jobs.locations.cleanup(self.journal)
        self.assertFalse(self.journal.exists())
        self.assertFalse(path.exists())
        self.assertTrue(self.keep.exists())

    def test_missing_drive_and_failed_journal_never_fall_back(self):
        unavailable = self.root / "missing"
        with self.assertRaisesRegex(ValueError, "unavailable"):
            with jobs.locations.session(self.folder, {"cache": unavailable}, self.journal):
                self.fail()
        self.assertFalse(unavailable.exists())
        with patch.object(wire, "save", side_effect=OSError("full")), self.assertRaises(OSError):
            with jobs.locations.session(self.folder, {}, self.journal):
                self.fail()
        self.assertEqual(list(self.folder.iterdir()), [self.keep])

    def test_cli_settings_persist_and_results_override(self):
        config = self.root / "private"
        with patch.object(wire, "BASE", config), contextlib.redirect_stdout(io.StringIO()):
            network.main(["locations", "--derived", str(self.folder), "--results", str(self.folder)])
            self.assertEqual(jobs.locations.host_settings(config / "Host"), dict(derived=self.folder))
            self.assertEqual(jobs.locations.result_parent(config, None), self.folder)
            self.assertEqual(jobs.locations.result_parent(config, self.keep), self.keep)
            with self.assertRaises(ValueError):
                network.main(["locations", "--xcode", str(self.folder)])
            network.main(["locations", "--derived", "default"])
            self.assertEqual(jobs.locations.read(config), {"results": str(self.folder)})
            network.main(["locations", "--reset"])
            self.assertEqual(jobs.locations.read(config), {})
        self.assertEqual(list(self.folder.iterdir()), [self.keep])

    def test_no_remote_path_overrides(self):
        for key in jobs.locations.KEYS:
            with self.assertRaises(ValueError):
                jobs.validate(dict(MAC, **{key: str(self.keep)}))

    @unittest.skipUnless(os.environ.get("TESTRELAY_TEST_XCODE_PATHS"), "Requires full Xcode")
    def test_xcode_resolves_build_settings_for_both_storage_modes(self):
        base = Path(__file__).resolve().parents[1]
        job = dict(MAC, project="Examples/Probe/DesktopProbe.xcodeproj", scheme="DesktopProbe")
        for overrides in ({}, dict(derived=self.folder, products=self.folder, cache=self.folder,
                                    modules=self.folder, staging=self.folder, intermediates=self.folder)):
            with jobs.locations.session(self.root, overrides, self.journal) as layout:
                args = jobs.xcode_arguments(job, layout, None)
                args.remove("test")
                i = args.index("-resultBundlePath")
                del args[i:i+2]
                raw = sp.check_output(args + ["-showBuildSettings", "-json"], cwd=base,
                                      env=jobs.environment(layout), timeout=90, stderr=sp.PIPE)
                settings = json.loads(raw)[0]["buildSettings"]
                for key, path in layout.settings().items():
                    self.assertEqual(settings[key], str(path), key)
                for key in ("BUILD_DIR", "BUILD_ROOT", "BUILT_PRODUCTS_DIR", "CONFIGURATION_BUILD_DIR",
                            "CONFIGURATION_TEMP_DIR", "DERIVED_FILES_DIR", "DERIVED_SOURCES_DIR",
                            "DWARF_DSYM_FOLDER_PATH", "INSTALL_ROOT", "OBJECT_FILE_DIR", "PROJECT_TEMP_DIR",
                            "PROJECT_TEMP_ROOT", "SDK_STAT_CACHE_PATH", "TARGET_BUILD_DIR", "TARGET_TEMP_DIR",
                            "TEMP_DIR", "TEMP_FILES_DIR", "TEMP_ROOT", "TEMP_SANDBOX_DIR", "UNINSTALLED_PRODUCTS_DIR"):
                    path = Path(settings[key])
                    self.assertTrue(path.is_relative_to(layout.root) or
                                    (overrides and path.is_relative_to(layout.derived.parent)), key)
