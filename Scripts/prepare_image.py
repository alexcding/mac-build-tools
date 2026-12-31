#!/usr/bin/env python3
"""Install the pinned Xcode 27.3 Mac image, optionally preparing a UI-test base."""

import argparse
import contextlib
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

# https://github.com/cirruslabs/macos-image-templates/pkgs/container/macos-golden-gate-xcode
DIGEST = "94b7a957fc748b3e0a8c70a13f51bd81500cd7114b08669525b50446275fc896"
IMAGE = "ghcr.io/cirruslabs/macos-golden-gate-xcode@sha256:" + DIGEST
NAME = "readonly.nosync"
LEGACY_NAME = "Xcode-27.3.nosync"
COMPRESSION_FORMATS = {"fast": "ULFO", "small": "ULMO"}
RUNTIME_PLATFORMS = ("iOS", "tvOS", "watchOS", "visionOS")
AT_FDCWD = -2
RENAME_EXCL = 0x4
libc = ctypes.CDLL(None, use_errno=True)


def library_image(library):
    # Respect installations made before the base was named readonly.
    target = library / NAME
    previous = library / LEGACY_NAME
    return previous if not os.path.lexists(target) and os.path.lexists(previous) else target


def regular(path):
    stream = os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb")
    if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
        stream.close()
        raise ValueError(f"Expected a regular file at {path}")
    return stream


def clone_file(stream, target, mode):
    if libc.fclonefileat(stream.fileno(), AT_FDCWD, os.fsencode(target), 0):
        raise OSError(ctypes.get_errno(), f"APFS clone failed for {target.name}")
    target.chmod(mode)


def check_piece(stream, size, expected):
    digest = hashlib.sha256()
    while size:
        data = stream.read(min(size, 4 << 20))
        if not data:
            raise ValueError("Truncated image")
        digest.update(data)
        size -= len(data)
    if "sha256:" + digest.hexdigest() != expected:
        raise ValueError("Image content failed verification")


def disk_stream(folder, name="disk.img"):
    stream = regular(folder / name)
    # This is a single sequential pass. Avoid displacing the host's working
    # files from the filesystem cache.
    if hasattr(fcntl, "F_NOCACHE"):
        try:
            fcntl.fcntl(stream, fcntl.F_NOCACHE, 1)
        except OSError:
            pass  # A volume without this hint can still be verified.
    return stream


def disk_name(folder):
    disks = [name for name in ("disk.img", "disk.dmg") if os.path.lexists(folder / name)]
    if len(disks) != 1:
        raise ValueError("Expected exactly one disk image")
    return disks[0]


def source_layers(folder):
    with regular(folder / "manifest.json") as stream:
        manifest = stream.read(1 << 20)
        if stream.read(1) or hashlib.sha256(manifest).hexdigest() != DIGEST:
            raise ValueError("Unexpected Xcode image manifest")
    return json.loads(manifest)["layers"]


def verify(folder):
    config, *pieces, nvram = source_layers(folder)
    for name, layer in [("config.json", config), ("nvram.bin", nvram)]:
        with regular(folder / name) as stream:
            check_piece(stream, layer["size"], layer["digest"])
            if stream.read(1):
                raise ValueError(f"Unexpected data in {name}")
    with disk_stream(folder) as stream:
        for index, piece in enumerate(pieces, 1):
            info = piece["annotations"]
            check_piece(stream, int(info["org.cirruslabs.tart.uncompressed-size"]),
                        info["org.cirruslabs.tart.uncompressed-content-digest"])
            if index % 16 == 0 or index == len(pieces):
                print(f"Verified {index}/{len(pieces)} disk layers", flush=True)
        if stream.read(1):
            raise ValueError("Unexpected trailing disk data")


def local_receipt(folder):
    # Provisioning a VM changes its disk and NVRAM. A local receipt can
    # detect corruption but must never authorize an import or download.
    with regular(folder / "local-checksums.json") as stream:
        receipt = json.loads(stream.read(16384))
        if stream.read(1) or not isinstance(receipt, dict) or receipt.get("source") != IMAGE:
            raise ValueError("Unexpected local image receipt")
    files = receipt.get("files")
    if (not isinstance(files, dict) or files.get("manifest.json") != "sha256:" + DIGEST or
            files.get("config.json") != source_layers(folder)[0]["digest"]):
        raise ValueError("Unexpected local image source or configuration")
    disk = disk_name(folder)
    expected = {"manifest.json", "config.json", "nvram.bin", disk}
    if "runtime" in receipt:
        validate_runtime(receipt["runtime"])
        expected.add("runtime.asif")
        if disk != "disk.dmg" or not os.path.lexists(folder / "runtime.asif"):
            raise ValueError("Incomplete simulator template")
    elif os.path.lexists(folder / "runtime.asif"):
        raise ValueError("Unexpected simulator layer")
    if set(files) != expected:
        raise ValueError("The local receipt does not match the VM files")
    return receipt


def validate_runtime(info):
    if (not isinstance(info, dict) or info.get("version") != 1 or
            info.get("platform") not in RUNTIME_PLATFORMS or
            type(info.get("blockSize")) is not int or info["blockSize"] not in (512, 4096) or
            type(info.get("blockCount")) is not int or not 0 < info["blockCount"] < (1 << 40)):
        raise ValueError("Invalid simulator disk geometry or platform")


def payload_digest(receipt):
    payload = receipt.get("payload")
    digest = payload.get("disk.img") if isinstance(payload, dict) else None
    if not isinstance(digest, str) or not re.fullmatch("sha256:[a-f0-9]{64}", digest):
        raise ValueError("Expected a compressed base with a valid disk checksum")
    return digest


def runtime_info(folder):
    if not os.path.lexists(folder / "local-checksums.json"):
        if os.path.lexists(folder / "runtime.asif"):
            raise ValueError("Missing simulator layer receipt")
        return None
    receipt = local_receipt(folder)
    if "runtime" in receipt:
        payload_digest(receipt)
        with regular(folder / "runtime.asif") as layer:
            if os.fstat(layer.fileno()).st_mode & 0o222 or layer.read(4) != b"shdw":
                raise ValueError("Expected a read-only ASIF simulator layer")
        return receipt["runtime"]
    return None


def verify_local(folder):
    files = local_receipt(folder)["files"]
    for name in files:
        if name == "manifest.json":
            continue  # source_layers checked the entire manifest.
        with disk_stream(folder, name) as stream:
            size = os.fstat(stream.fileno()).st_size
            if size == 0:
                raise ValueError(f"Empty {name}")
            check_piece(stream, size, files.get(name))
            if stream.read(1):
                raise ValueError(f"Unexpected data in {name}")
    print("Verified locally customized VM against its local checksums")


def prepare_ui_base(image, *, compact, release_source):
    if __package__:
        from . import ui_image
    else:
        import ui_image
    return ui_image.prepare(image, compact=compact, release_source=release_source)


def install(source, destination, *, ui_only=False, compact=None):
    # An imported cache belongs to the caller and is never deleted.
    return install_from(contextlib.nullcontext(source), destination, ui_only=ui_only, compact=compact)


def install_from(source_context, destination, *, ui_only, compact):
    if compact and not ui_only:
        raise ValueError("Compression requires a UI-test installation")
    if compact is not None and compact not in COMPRESSION_FORMATS:
        raise ValueError("Unknown compression option")
    if os.path.lexists(destination):
        raise FileExistsError(f"An image already exists at {destination}")
    # Clone first so the bytes we verify are exactly those we publish.
    # Never copy a cache's settings, links or additional files into the library.
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".verify-", suffix=".nosync") as work, \
            contextlib.ExitStack() as staging:
        source = staging.enter_context(source_context)
        # The prepared disk is a sibling of this private clone. Once it is
        # stopped we can release both the clone and any temporary download.
        image = Path(staging.enter_context(tempfile.TemporaryDirectory(dir=work, prefix="image-")))
        for name in ("manifest.json", "config.json", "disk.img", "nvram.bin"):
            with regular(source / name) as stream:
                clone_file(stream, image / name, 0o400)
        verify(image)
        if ui_only:
            # Only a newly verified publisher image can enter provisioning.
            # Never boot an existing library VM on the strength of a local receipt.
            image = prepare_ui_base(image, compact=compact, release_source=staging.close)
        publish(image, destination)


def publish(image, destination):
    # Moving a directory between parents on macOS requires write permission
    # on it. Lock the same inode after the exclusive rename.
    fd = os.open(image, os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY)
    try:
        if libc.renamex_np(os.fsencode(image), os.fsencode(destination), RENAME_EXCL):
            raise OSError(ctypes.get_errno(), f"Cannot publish {destination}")
        os.fchmod(fd, 0o500)
    finally:
        os.close(fd)


@contextlib.contextmanager
def download(library, *, progress=None):
    if shutil.disk_usage(library).free < 87_236_404_000:
        raise ValueError("Free at least 87.24 GB for the base image, plus room for your session.")
    with tempfile.TemporaryDirectory(dir=library, prefix=".download-", suffix=".nosync") as stage:
        env = dict(os.environ, TART_HOME=stage, TART_NO_AUTO_PRUNE="1")
        print(f"Downloading 70.3 GB from {IMAGE}", flush=True)
        output = dict(stdout=progress, stderr=subprocess.STDOUT) if progress is not None else {}
        subprocess.run(["tart", "pull", IMAGE], env=env, check=True, **output)
        if progress is not None:
            progress.write(b"\n100%\n")
            progress.flush()
        cache = Path(stage) / "cache" / "OCIs"
        manifests = list(cache.rglob("manifest.json"))
        if len(manifests) != 1:
            raise ValueError("Expected one Tart image in the isolated cache")
        yield manifests[0].parent


def pull(library, destination, *, ui_only=False, compact=None, progress=None):
    return install_from(download(library, progress=progress), destination, ui_only=ui_only, compact=compact)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--download", action="store_true", help="Fetch 70.3 GB through Tart and verify the 87.2 GB base")
    choice.add_argument("--from-cache", type=Path, help="Import an already pulled OCI directory on this volume")
    choice.add_argument("--verify", action="store_true", help="Check the original image against the publisher's manifest")
    choice.add_argument("--verify-local", action="store_true", help="Check a customized image against its local checksums")
    parser.add_argument("--ui-only", action="store_true",
                        help="On a new import, remove CI and unrelated toolchains in a private guest and run a Mac UI test")
    parser.add_argument("--compact", nargs="?", const="fast", choices=COMPRESSION_FORMATS,
                        help="With --ui-only, compress and test the base. Choose fast (default) or small (slower boot).")
    parser.add_argument("--folder", type=Path, required=True, help="The folder that keeps your VM images")
    args = parser.parse_args()
    if platform.system() != "Darwin" or platform.machine() != "arm64" or int(platform.mac_ver()[0].split(".")[0]) < 27:
        parser.error("This image requires an Apple silicon Mac with macOS 27 or newer.")
    library = args.folder.expanduser().absolute()
    destination = library_image(library)
    if args.compact and not args.ui_only:
        parser.error("--compact requires --ui-only on a new installation.")
    if args.ui_only and (args.verify or args.verify_local or os.path.lexists(destination)):
        parser.error("--ui-only requires a new --download or --from-cache installation. Existing images are left alone.")
    if args.verify or args.verify_local or os.path.lexists(destination):
        if destination.is_symlink() or not destination.is_dir():
            parser.error(f"Expected a local image folder at {destination}")
        if args.verify_local:
            verify_local(destination)
        elif os.path.lexists(destination / "local-checksums.json") and not args.verify:
            parser.error("A customized VM is installed. Use --verify-local to check it.")
        else:
            verify(destination)
    else:
        library.mkdir(mode=0o700, parents=True, exist_ok=True)
        if args.from_cache is not None:
            install(args.from_cache, destination, ui_only=args.ui_only, compact=args.compact)
        elif args.download:
            pull(library, destination, ui_only=args.ui_only, compact=args.compact)
    print(destination)


if __name__ == "__main__":
    os.umask(0o077)
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
