import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess as sp
import tempfile
import unittest
from unittest.mock import patch

from Scripts import prepare_image as image, runtime_image as runtime, ui_image, vm_probe, vm_run, vm_setup


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.base = self.root / image.NAME
        self.vm = self.root / "setup"
        self.ios = self.root / "iOS.nosync"
        self.base.mkdir()
        self.vm.mkdir()
        config = b'{"version":1,"arch":"arm64","os":"darwin"}'
        manifest = json.dumps({"annotations": {}, "layers": [
            {"digest": "sha256:" + hashlib.sha256(config).hexdigest()}, {"annotations": {}}, {}]}).encode()
        for name, data in {"manifest.json": manifest, "config.json": config,
                           "nvram.bin": b"base", "disk.dmg": b"compressed"}.items():
            (self.base / name).write_bytes(data)
            (self.base / name).chmod(0o400)
        pinned = patch.object(image, "DIGEST", hashlib.sha256(manifest).hexdigest())
        pinned.start()
        self.addCleanup(pinned.stop)
        self.digest = "sha256:" + "a" * 64
        ui_image.write_receipt(self.base, self.digest)
        self.layout = dict(version=1, platform="iOS", blockSize=512, blockCount=23000)
        (self.vm / "overlay.asif").write_bytes(b"shdwguest")
        (self.vm / "nvram.bin").write_bytes(b"new")

    def publish(self):
        runtime.freeze(self.base, self.vm, self.layout, self.ios)

    def test_freezing_and_resuming_use_only_private_copies(self):
        original = {f.name: f.read_bytes() for f in self.base.iterdir()}
        self.assertTrue(vm_setup.status(self.base)["canInstallRuntime"])
        self.publish()
        with self.assertRaises(FileExistsError):
            self.publish()
        self.assertEqual(self.ios.stat().st_mode & 0o777, 0o500)
        for file in self.ios.iterdir():
            self.assertEqual(file.stat().st_mode & 0o777, 0o400)
        state = vm_setup.status(self.base)
        self.assertFalse(state["canInstallRuntime"])
        self.assertEqual(state["otherTemplates"], ["iOS.nosync"])
        self.assertGreater(state["iosRuntimeBytes"], 0)
        self.assertEqual((self.ios / "nvram.bin").read_bytes(), b"new")
        with contextlib.redirect_stdout(io.StringIO()):
            image.verify_local(self.ios)
        home = self.root / "home"
        stage = home / "vms/image"
        stage.mkdir(parents=True)
        disk = self.root / "disk.img"
        disk.write_bytes(b"shdw")
        runtime.stage(self.ios, stage, disk, None)
        self.assertEqual((home / "cache/content/sha256" / ("a" * 64)).resolve(), disk)
        self.assertFalse((stage / "disk.img").exists())
        self.assertEqual((stage / "overlay.asif").read_bytes(), b"shdwguest")
        (stage / "overlay.asif").write_bytes(b"only in the clone")
        self.assertEqual((self.ios / "runtime.asif").read_bytes(), b"shdwguest")
        self.assertEqual({f.name: f.read_bytes() for f in self.base.iterdir()}, original)
        self.assertEqual(json.loads((stage / "manifest.json").read_bytes())["annotations"]
                         ["org.cirruslabs.tart.uncompressed-disk-size"], str(23000 * 512))

    def test_runtime_corruption_never_falls_back_to_a_plain_mac(self):
        self.publish()
        self.ios.chmod(0o700)
        layer = self.ios / "runtime.asif"
        layer.chmod(0o600)
        layer.write_bytes(b"shdwcorrupt")
        with self.assertRaises(ValueError):
            vm_setup.inspect_image(self.ios)
        layer.chmod(0o400)
        with self.assertRaisesRegex(ValueError, "verification"):
            image.verify_local(self.ios)
        layer.unlink()
        with self.assertRaisesRegex(ValueError, "Incomplete"):
            vm_setup.inspect_image(self.ios)
        layer.symlink_to("disk.dmg")
        self.assertNotIn("iOS.nosync", vm_setup.other_templates(self.base))
        with self.assertRaises(OSError):
            vm_setup.inspect_image(self.ios)

    def test_malformed_metadata_cannot_choose_a_content_store_path(self):
        for invalid in ["sha256:../outside", "/tmp/bad", "sha256:" + "0" * 63, None]:
            with self.assertRaises(ValueError):
                image.payload_digest({"payload": {"disk.img": invalid}})
        for field, value in [("blockSize", 3), ("blockCount", -1), ("blockCount", True),
                             ("blockCount", 2**62), ("platform", "../macOS")]:
            with self.assertRaises(ValueError):
                image.validate_runtime(dict(self.layout, **{field: value}))

    def test_offline_import_snapshots_one_complete_export_and_rejects_links(self):
        bundle = self.root / "test.exportedBundle"
        bundle.mkdir()
        (bundle / "ExportedMetadata.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "com.apple.MobileAsset.iOSSimulatorRuntime"}))
        (bundle / "Restore").mkdir()
        (bundle / "Restore/blob").write_bytes(b"guest data")
        with runtime.offline_share(bundle, "iOS") as share:
            self.assertEqual(list(share.iterdir()), [share / bundle.name])
            (bundle / "Restore/blob").write_bytes(b"changed")
            self.assertEqual((share / bundle.name / "Restore/blob").read_bytes(), b"guest data")
        self.assertFalse(share.exists())
        with self.assertRaisesRegex(ValueError, "does not match"), runtime.offline_share(bundle, "tvOS"):
            self.fail("Unexpected import")
        (bundle / "link").symlink_to(self.base)
        with self.assertRaises(OSError), runtime.offline_share(bundle, "iOS"):
            self.fail("Unexpected link")

    def test_only_setup_vm_can_download_a_runtime(self):
        with self.assertRaises(ValueError), vm_probe.guest("base", share=self.root, download_runtime=True):
            self.fail("Never combine a network with a host share")
        with patch.object(vm_probe, "vm_slot", return_value=contextlib.nullcontext()), \
                patch.object(vm_probe, "local_image", return_value=contextlib.nullcontext("base")), \
                patch.object(vm_probe, "guest", return_value=contextlib.nullcontext("clone")) as guest, \
                patch.object(sp, "run", side_effect=sp.CalledProcessError(1, ["tart"])) as command, \
                patch.object(runtime.shutil, "disk_usage") as usage, contextlib.redirect_stdout(io.StringIO()):
            usage.return_value.free = 40_000_000_000
            with self.assertRaises(sp.CalledProcessError):
                runtime.install(self.base, "iOS")
            self.assertEqual(command.call_count, 1)
            argv = command.call_args.args[0]
            self.assertEqual(argv[:5], ["tart", "exec", "clone", "/bin/sh", "-c"])
            self.assertIn("kern.hv_vmm_present", argv[5])
            self.assertIn("xcodebuild -downloadPlatform", argv[5])
            self.assertEqual(argv[-2:], ["iOS", "download"])
            self.assertTrue(guest.call_args.kwargs["download_runtime"])
            self.assertFalse(self.ios.exists())

    def test_simulator_memory_is_only_used_for_the_layered_image(self):
        self.publish()
        for folder, gib in [(self.base, 4), (self.ios, 8)]:
            with patch.object(vm_probe, "local_image", return_value=contextlib.nullcontext("base")), \
                    patch.object(vm_probe, "guest", return_value=contextlib.nullcontext("clone")) as guest, \
                    vm_run.desktop(folder, window=True):
                self.assertEqual(guest.call_args.kwargs, dict(
                    window=True, cpus=4, display="1440x900px@80", memory_gib=gib))
        with patch.object(vm_probe, "local_image", return_value=contextlib.nullcontext("base")), \
                patch.object(vm_probe, "guest", return_value=contextlib.nullcontext("clone")) as guest, \
                vm_run.desktop(self.ios, memory_gib=6):
            self.assertEqual(guest.call_args.kwargs["memory_gib"], 6)
        for invalid in (-1, 3, 17):
            with self.assertRaises(ValueError), vm_probe.guest("base", memory_gib=invalid):
                self.fail("Do not clone a VM with an invalid memory setting")
