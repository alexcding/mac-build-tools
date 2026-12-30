"""Optional simulator layers for the prepared Xcode template. Setup runs only in a clone."""
import contextlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess as sp
import tempfile
import time

if __package__:
    from . import prepare_image as image, ui_image, vm_probe as probe
else:
    import prepare_image as image
    import ui_image
    import vm_probe as probe


def stage(folder, base, disk, new_layer):
    """Reconstruct Tart's stack in this job's private content store.

    The mounted ASIF is immutable. Only the writable layer and NVRAM of
    the disposable clone change. Never register the disk in ~/.tart.
    """
    receipt = image.local_receipt(folder)
    digest = image.payload_digest(receipt)
    content = base.parents[1] / "cache/content/sha256" / digest.split(":")[1]
    content.parent.mkdir(mode=0o700, parents=True)
    content.symlink_to(disk)
    overlay = base / "overlay.asif"
    if new_layer is None:
        layout = receipt["runtime"]
        with image.regular(folder / "runtime.asif") as source:
            image.clone_file(source, overlay, 0o600)
    else:
        helper = Path(__file__).with_name("VMOverlay.swift")
        size, count = sp.check_output(["/usr/bin/swift", helper, disk, overlay],
                                      text=True, timeout=120).split()
        new_layer.update(version=1, blockSize=int(size), blockCount=int(count))
        layout = new_layer
    image.validate_runtime(layout)
    with image.regular(folder / "manifest.json") as source:
        manifest = json.loads(source.read(1 << 20))
    attrs = manifest["annotations"]
    attrs["org.cirruslabs.tart.disk.block-size"] = str(layout["blockSize"])
    attrs["org.cirruslabs.tart.uncompressed-disk-size"] = str(layout["blockSize"] * layout["blockCount"])
    manifest["layers"][1]["annotations"]["org.cirruslabs.tart.disk-file-content-digest"] = digest
    (base / "manifest.json").write_text(json.dumps(manifest))


def freeze(folder, vm, layout, destination):
    """Publish a new standalone library entry without overwriting either template."""
    image.validate_runtime(layout)
    receipt = image.local_receipt(folder)
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".runtime-", suffix=".nosync") as work:
        target = Path(work) / "image"
        target.mkdir(mode=0o700)
        for name in ("manifest.json", "config.json", "disk.dmg"):
            with image.regular(folder / name) as source:
                image.clone_file(source, target / name, 0o400)
        for source, name in (("overlay.asif", "runtime.asif"), ("nvram.bin", "nvram.bin")):
            with image.regular(vm / source) as data:
                image.clone_file(data, target / name, 0o400)
            receipt["files"][name] = ui_image.checksum(target, name)
        receipt["runtime"] = layout
        ui_image.save_receipt(target, receipt)
        image.runtime_info(target)
        image.publish(target, destination)


@contextlib.contextmanager
def offline_share(bundle, platform):
    """Share an APFS snapshot of one Apple export, never its parent directory."""
    if bundle is None:
        yield None
        return
    if (bundle.is_symlink() or not bundle.is_dir() or
            not re.fullmatch(r"[A-Za-z0-9_.-]+\.exportedBundle", bundle.name)):
        raise ValueError("Choose a local Xcode .exportedBundle folder.")
    with image.regular(bundle / "ExportedMetadata.plist") as metadata:
        info = plistlib.loads(metadata.read(1 << 20))
    if info.get("CFBundleIdentifier") != f"com.apple.MobileAsset.{platform}SimulatorRuntime":
        raise ValueError("The Xcode runtime export does not match the requested platform.")
    with tempfile.TemporaryDirectory(prefix="mc-runtime-") as directory:
        share = Path(directory)
        def snapshot(src, dst):
            dst.mkdir(mode=0o700)
            for entry in src.iterdir():
                if stat.S_ISDIR(entry.lstat().st_mode):
                    snapshot(entry, dst / entry.name)
                else:
                    with image.regular(entry) as data:
                        image.clone_file(data, dst / entry.name, 0o400)
        snapshot(bundle, share / bundle.name)
        yield share


# No command or project from the user is evaluated in the setup VM.
# In particular, even the *download* must run inside the guest. Xcode
# may register a platform on the downloading Mac even with -exportPath.
PROVISION = r'''
set -eu
test "$(/usr/sbin/sysctl -n kern.hv_vmm_present)" = 1
test "$(id -u)" != 0
/usr/bin/xcodebuild -checkFirstLaunchStatus
if [ "$2" = import ]; then
    cd "/Volumes/My Shared Files/Developer"
    set -- *.exportedBundle
    test $# -eq 1 && test -d "$1"
    /usr/bin/sudo -n /usr/bin/xcodebuild -importPlatform "$PWD/$1"
else
    /usr/bin/xcodebuild -downloadPlatform "$1" -architectureVariant arm64
fi
'''


def install(folder, platform, bundle=None):
    if platform not in image.RUNTIME_PLATFORMS:
        raise ValueError("Unknown Xcode platform.")
    destination = folder.with_name(platform + ".nosync")
    if os.path.lexists(destination):
        raise FileExistsError(f"An image already exists at {destination}. Nothing was replaced.")
    if image.disk_name(folder) != "disk.dmg" or image.runtime_info(folder):
        raise ValueError("Select the original compressed Xcode template.")
    image.payload_digest(image.local_receipt(folder))
    if shutil.disk_usage(folder.parent).free < 25_000_000_000:
        raise ValueError("Allow 25 GB of temporary space for simulator setup.")
    layout = {"platform": platform}
    with probe.vm_slot(True):
        image.verify_local(folder)
        with offline_share(bundle, platform) as share, probe.local_image(folder, new_layer=layout) as base:
            with probe.guest(base, share=share, cpus=4, download_runtime=share is None) as name:
                print(f"Installing the {platform} runtime in a fresh setup VM", flush=True)
                sp.run([probe.TART, "exec", name, "/bin/sh", "-c", PROVISION, "mc-runtime",
                        platform, "import" if share else "download"], check=True, timeout=7200)
                time.sleep(15)  # Let Xcode finish registering the imported component before shutdown.
                stopped = ui_image.stop_guest(name)
                freeze(folder, stopped, layout, destination)
    print(f"Prepared {destination}", flush=True)
