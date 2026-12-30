import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import sys
import tempfile
import unittest
from unittest.mock import call, patch

from Scripts import prepare_image as image
from Scripts import compact_image, ui_image


def layer(payload):
    return {"size": len(payload), "digest": "sha256:" + hashlib.sha256(payload).hexdigest()}


def piece(payload):
    info = layer(payload)
    return {"annotations": {"org.cirruslabs.tart.uncompressed-size": str(info["size"]),
                            "org.cirruslabs.tart.uncompressed-content-digest": info["digest"]}}


class PrepareImageTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.cache = root / "cache"
        self.cache.mkdir()
        self.dest = root / image.NAME
        self.payloads = {"config.json": b"config", "disk.img": b"firstsecond",
                         "nvram.bin": b"nvram", "ignored": b"other"}
        manifest = json.dumps({"layers": [layer(b"config"), piece(b"first"),
                                         piece(b"second"), layer(b"nvram")]}).encode()
        self.payloads["manifest.json"] = manifest
        for name, content in self.payloads.items():
            (self.cache / name).write_bytes(content)
        mock = patch.object(image, "DIGEST", hashlib.sha256(manifest).hexdigest())
        mock.start()
        self.addCleanup(mock.stop)

    def test_only_publishes_verified_files_and_never_overwrites(self):
        image.install(self.cache, self.dest)
        self.assertEqual(self.dest.stat().st_mode & 0o777, 0o500)
        self.assertEqual(set(p.name for p in self.dest.iterdir()), self.payloads.keys() - {"ignored"})
        for file in self.dest.iterdir():
            self.assertEqual(file.stat().st_mode & 0o777, 0o400)
        with self.assertRaises(FileExistsError):
            image.install(self.cache, self.dest)
        (self.cache / "disk.img").write_bytes(b"changed")
        image.verify(self.dest)
        self.assertEqual((self.dest / "disk.img").read_bytes(), b"firstsecond")

    def test_corruption_truncation_or_extra_bytes_leave_no_image(self):
        for name in ["config.json", "nvram.bin", "disk.img", "manifest.json"]:
            file = self.cache / name
            data = self.payloads[name]
            for bad in [data[:-1], data + b"!", data[:-1] + b"!"]:
                with self.subTest(name=name, bad=bad):
                    file.write_bytes(bad)
                    with self.assertRaises(ValueError):
                        image.install(self.cache, self.dest)
                    self.assertEqual(list(self.cache.parent.iterdir()), [self.cache])
            file.write_bytes(data)

    def test_symlinked_source_is_refused(self):
        disk = self.cache / "disk.img"
        disk.rename(self.cache / "elsewhere")
        disk.symlink_to(self.cache / "elsewhere")
        with self.assertRaises(OSError):
            image.install(self.cache, self.dest)
        self.assertFalse(self.dest.exists())

    def test_customized_disk_can_be_checked_locally_but_cannot_replace_the_pinned_import(self):
        (self.cache / "disk.img").write_bytes(b"customized")
        (self.cache / "nvram.bin").write_bytes(b"updated")
        receipt = {"source": image.IMAGE, "files": {
            name: layer((self.cache / name).read_bytes())["digest"]
            for name in ("manifest.json", "config.json", "nvram.bin", "disk.img")
        }}
        (self.cache / "local-checksums.json").write_text(json.dumps(receipt))
        image.verify_local(self.cache)
        with self.assertRaises(ValueError):
            image.verify(self.cache)
        with self.assertRaises(ValueError):
            image.install(self.cache, self.dest)
        self.assertFalse(self.dest.exists())
        for name in receipt["files"]:
            path = self.cache / name
            old = path.read_bytes()
            path.write_bytes(old + b"!")
            with self.assertRaises(ValueError):
                image.verify_local(self.cache)
            path.write_bytes(old)

    def test_local_receipt_must_be_regular_and_match_the_source(self):
        receipt = self.cache / "local-checksums.json"
        receipt.write_text(json.dumps({"source": "other"}))
        with self.assertRaises(ValueError):
            image.verify_local(self.cache)
        receipt.unlink()
        receipt.symlink_to("manifest.json")
        with self.assertRaises(OSError):
            image.verify_local(self.cache)

    def test_compressed_receipt_requires_one_matching_disk_and_pinned_config(self):
        raw, archive = self.cache / "disk.img", self.cache / "disk.dmg"
        raw.rename(archive)
        with self.assertRaises(ValueError):
            ui_image.write_receipt(self.cache)
        payload = layer(b"uncompressed")["digest"]
        ui_image.write_receipt(self.cache, payload)
        receipt = json.loads((self.cache / "local-checksums.json").read_bytes())
        self.assertEqual(receipt["payload"], {"disk.img": payload})
        self.assertEqual(set(receipt["files"]), {"manifest.json", "nvram.bin", "config.json", "disk.dmg"})
        image.verify_local(self.cache)
        raw.symlink_to("missing")
        with self.assertRaisesRegex(ValueError, "exactly one"), ui_image.probe.local_image(self.cache):
            self.fail("Ambiguous disk accepted")
        with self.assertRaisesRegex(ValueError, "exactly one"):
            image.verify_local(self.cache)
        raw.unlink()
        archive.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "failed verification"):
            image.verify_local(self.cache)
        archive.rename(raw)
        with self.assertRaisesRegex(ValueError, "receipt"):
            image.verify_local(self.cache)

    def test_compression_requires_a_verified_new_ui_install(self):
        with patch.object(compact_image, "compress") as compress, patch.object(ui_image, "prepare") as prepare:
            with self.assertRaises(ValueError):
                image.install(self.cache, self.dest, compact="fast")
            (self.cache / "disk.img").write_bytes(b"corrupt")
            with self.assertRaises(ValueError):
                image.install(self.cache, self.dest, ui_only=True, compact="small")
            prepare.assert_not_called()
            compress.assert_not_called()
            self.assertFalse(self.dest.exists())

    def test_compact_provisioning_releases_staging_before_packing_and_tests_the_final_copy(self):
        steps = []

        @contextlib.contextmanager
        def inputs():
            yield self.cache
            steps.append("release")

        def stop(name, source, destination):
            steps.append("stop")
            destination.mkdir()
            for file in source.iterdir():
                with image.regular(file) as stream:
                    image.clone_file(stream, destination / file.name, 0o400)

        def pack(folder, *, encoding):
            self.assertEqual(steps, ["stop", "release"])
            self.assertFalse(list(folder.parent.glob("image-*")))
            self.assertEqual(encoding, "ULMO")
            steps.append("pack")
            (folder / "disk.img").rename(folder / "disk.dmg")
            return folder, layer(b"original")["digest"]

        def boot(folder):
            return contextlib.nullcontext(image.disk_name(folder))

        def test(name, *args, **kwargs):
            self.assertEqual(name, "disk.dmg")
            self.assertTrue(kwargs["build_in_guest"])
            steps.append("test")

        with patch.object(ui_image.probe, "vm_slot", return_value=contextlib.nullcontext()), \
                patch.object(ui_image.probe, "local_image", side_effect=boot), \
                patch.object(ui_image.probe, "guest", side_effect=contextlib.nullcontext), \
                patch.object(ui_image, "profile"), patch.object(ui_image, "save_stopped_copy", side_effect=stop), \
                patch.object(compact_image, "compress", side_effect=pack), \
                patch.object(ui_image.probe, "run_test", side_effect=test):
            image.install_from(inputs(), self.dest, ui_only=True, compact="small")
        self.assertEqual(steps, ["stop", "release", "pack", "test"])
        self.assertEqual((self.cache / "disk.img").read_bytes(), self.payloads["disk.img"])
        self.assertIn("ULMO", (self.dest / "local-checksums.json").read_text())
        image.verify_local(self.dest)

    @unittest.skipUnless(sys.platform == "darwin" and int(platform.mac_ver()[0].split(".")[0]) >= 27,
                         "Disk Utility image support requires macOS 27")
    def test_compressed_disk_round_trip_with_a_private_shadow_and_cleanup(self):
        original = self.cache / "disk.img"
        original.unlink()
        compact_image.diskutil("image", "create", "blank", "--format", "ASIF", "--fs", "None", "--size", "70M", original)
        content = original.read_bytes()
        folder, digest = compact_image.compress(self.cache)
        self.assertEqual(digest, layer(content)["digest"])
        self.assertFalse((folder / "disk.img").exists())
        self.assertTrue(all(p.stat().st_mode & 0o777 == 0o400 for p in folder.iterdir()))
        ui_image.write_receipt(folder, digest)
        image.verify_local(folder)
        with patch.dict(os.environ, TART_HOME="existing"):
            with self.assertRaisesRegex(RuntimeError, "interrupted"):
                with ui_image.probe.local_image(folder) as name:
                    temp = Path(os.environ["TART_HOME"])
                    link = temp / "vms" / name / "disk.img"
                    mounted = link.resolve()
                    self.assertTrue(mounted.parent.is_mount())
                    self.assertEqual(link.read_bytes(), content)
                    with link.open("r+b") as stream:
                        stream.write(b"test")
                    self.assertEqual(mounted.read_bytes()[:4], b"test")
                    raise RuntimeError("interrupted")
            self.assertEqual(os.environ["TART_HOME"], "existing")
            self.assertFalse(temp.exists())
            self.assertFalse(mounted.parent.parent.exists())
        with compact_image.mounted_disk(folder / "disk.dmg") as disk:
            self.assertEqual(disk.read_bytes(), content)
            with self.assertRaises(OSError):
                disk.open("r+b")
        self.assertEqual(original.read_bytes(), content)
        image.verify_local(folder)

    def test_failed_pull_leaves_regular_tart_home_and_library_alone(self):
        with patch.object(image.subprocess, "run", side_effect=OSError("failed")) as run, \
                patch.object(image.shutil, "disk_usage") as usage:
            usage.return_value.free = 100_000_000_000
            with self.assertRaises(OSError):
                image.pull(self.cache.parent, self.dest)
            self.assertEqual(run.call_args.args[0], ["tart", "pull", image.IMAGE])
            env = run.call_args.kwargs["env"]
            self.assertEqual(env["TART_NO_AUTO_PRUNE"], "1")
            self.assertEqual(Path(env["TART_HOME"]).parent, self.cache.parent)
            self.assertEqual(list(self.cache.parent.iterdir()), [self.cache])

    def test_insufficient_space_prevents_network_use(self):
        with patch.object(image.subprocess, "run") as run, patch.object(image.shutil, "disk_usage") as usage:
            usage.return_value.free = 40_000_000_000
            with self.assertRaises(ValueError):
                image.pull(self.cache.parent, self.dest)
            run.assert_not_called()

    def test_ui_install_checks_source_before_boot_and_discards_failures(self):
        with patch.object(ui_image, "prepare", side_effect=RuntimeError("guest failure")) as provision:
            self.dest.mkdir()
            with self.assertRaises(FileExistsError):
                image.install(self.cache, self.dest, ui_only=True)
            self.dest.rmdir()
            (self.cache / "disk.img").write_bytes(b"wrong")
            with self.assertRaises(ValueError):
                image.install(self.cache, self.dest, ui_only=True)
            provision.assert_not_called()
            (self.cache / "disk.img").write_bytes(self.payloads["disk.img"])
            with self.assertRaisesRegex(RuntimeError, "guest failure"):
                image.install(self.cache, self.dest, ui_only=True)
            self.assertNotEqual(provision.call_args.args[0], self.cache)
            self.assertEqual(list(self.cache.parent.iterdir()), [self.cache])

    def test_ui_install_publishes_only_the_stopped_disk_and_separate_nvram(self):
        def guest(base):
            self.assertEqual(base, "image")
            vm = Path(os.environ["TART_HOME"]) / "vms" / "clone"
            vm.mkdir()
            for name in ("disk.img", "nvram.bin", "config.json", "extra"):
                (vm / name).write_bytes(b"provisioned")
            return contextlib.nullcontext("clone")

        with patch.object(ui_image.probe, "vm_slot", return_value=contextlib.nullcontext()), \
                patch.object(ui_image.probe, "guest", side_effect=guest) as boot, \
                patch.object(ui_image, "profile") as profile, \
                patch.object(ui_image.subprocess, "run") as stop, \
                patch.object(ui_image.probe, "require_local_base") as stopped, \
                patch.object(ui_image.probe, "run_test") as test:
            image.install(self.cache, self.dest, ui_only=True)
            self.assertEqual(boot.call_count, 2)
            self.assertEqual(profile.call_args_list, [call("clone", "prepare"), call("clone", "verify")])
            self.assertEqual(stop.call_args.args[0][:3], ["tart", "stop", "clone"])
            stopped.assert_called_once_with("clone")
            self.assertTrue(test.call_args.kwargs["build_in_guest"])
            self.assertFalse(test.call_args.args[2])
        self.assertEqual({p.name for p in self.dest.iterdir()},
                         {"config.json", "manifest.json", "disk.img", "nvram.bin", "local-checksums.json"})
        self.assertTrue(all(p.stat().st_mode & 0o777 == 0o400 for p in self.dest.iterdir()))
        for name in ("disk.img", "nvram.bin"):
            self.assertEqual((self.dest / name).read_bytes(), b"provisioned")
            self.assertEqual((self.cache / name).read_bytes(), self.payloads[name])
        image.verify_local(self.dest)
        with self.assertRaises(ValueError):
            image.verify(self.dest)

    def test_ui_option_refuses_existing_library_before_downloading(self):
        with patch.object(Path, "home", return_value=self.cache.parent), \
                patch.object(image.platform, "mac_ver", return_value=("27.3", (), "")), \
                patch.object(image.platform, "system", return_value="Darwin"), \
                patch.object(image.platform, "machine", return_value="arm64"), \
                patch.object(sys, "argv", ["prepare_image", "--download", "--ui-only"]), \
                patch.object(sys, "stderr", io.StringIO()) as errors, patch.object(image, "pull") as pull:
            (Path.home() / "Documents/TestRelay/VMs" / image.NAME).mkdir(parents=True)
            with self.assertRaises(SystemExit) as failure:
                image.main()
            self.assertEqual(failure.exception.code, 2)
            self.assertIn("Existing images", errors.getvalue())
            pull.assert_not_called()

    def test_guest_profile_only_runs_on_disposable_names_over_tart(self):
        with patch.object(ui_image.subprocess, "run") as run:
            for name in ("image", "personal-mac", "--help", "mc-probe-short"):
                with self.assertRaises(ValueError):
                    ui_image.profile(name, "prepare")
            run.assert_not_called()
            name = "mc-probe-" + "1" * 32
            ui_image.profile(name, "verify")
            self.assertEqual(run.call_args.args[0], ["tart", "exec", "-i", name, "/usr/bin/python3",
                                                    "-I", "-", "verify"])
            compile(run.call_args.kwargs["input"], "profile", "exec")

    def test_slow_or_forced_stop_never_publishes_a_disk(self):
        with patch.object(ui_image.subprocess, "run"), patch.object(ui_image.time, "monotonic", side_effect=[0, 55]):
            with self.assertRaisesRegex(RuntimeError, "Shutdown"):
                ui_image.save_stopped_copy("clone", self.cache, self.dest)
        self.assertFalse(self.dest.exists())
