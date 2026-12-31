"""Disk Utility helpers for a compressed Mac Build Tools base (macOS 27+)."""

import contextlib
import fcntl
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time

if __package__:
    from . import prepare_image as image
else:
    import prepare_image as image


def diskutil(*args, timeout=240):
    return subprocess.check_output(["/usr/sbin/diskutil", *args], timeout=timeout, stdin=subprocess.DEVNULL)


def eject(mount):
    for attempt in range(5):
        if not mount.is_mount():
            return
        try:
            diskutil("eject", mount)
        except subprocess.CalledProcessError:
            if attempt == 4:
                raise
            time.sleep(0.4)
    if mount.is_mount():
        raise RuntimeError(f"Unable to detach {mount}")


@contextlib.contextmanager
def private_volume(archive, *, shadow=False, creating=False):
    """Never place a mount point in a tree deleted by TemporaryDirectory."""
    folder = Path(tempfile.mkdtemp(prefix="mc-disk-")).resolve()
    mount = folder / "base"
    args = ["image", "attach", "--nobrowse", "--mountOptions", "nodev,nosuid,noexec", "--plist", "--mountPoint", mount]
    try:
        if shadow:
            args += [archive, "--shadow", folder / "session.shadow"]
        elif creating:
            args += [archive]
        else:
            args += ["--readOnly", archive]
        result = plistlib.loads(diskutil(*args))
        points = [v["mount-point"] for v in result["system-entities"] if "mount-point" in v]
        if points != [str(mount)] or not mount.is_mount() or mount.resolve() != mount:
            raise ValueError("Unexpected private mount point")
        flags = os.statvfs(mount).f_flag
        if not flags & os.ST_NOSUID or bool(flags & os.ST_RDONLY) != (not shadow and not creating):
            raise ValueError("Unexpected private mount permissions")
        yield mount
    finally:
        eject(mount)
        shutil.rmtree(folder)


@contextlib.contextmanager
def mounted_disk(archive, *, writable=False):
    """Give one session its own local mount. A shadow captures the CLI probe's writes."""
    info = plistlib.loads(diskutil("image", "info", "--plist", archive))
    types = [p.get("content-hint") for p in info.get("Partitions", [])]
    if (info.get("Image Format") not in ("ULFO", "ULMO") or
            types != ["GUID_partition_scheme", "Apple_APFS", "Apple_APFS_Container", "Apple_APFS_Volume"]):
        raise ValueError("Expected a Mac Build Tools compressed base with one APFS volume.")
    with private_volume(archive, shadow=writable) as mount:
        disk = mount / "disk.img"
        with image.regular(disk) as stream:
            if stream.read(4) != b"shdw":
                raise ValueError("Expected an Apple sparse image in disk.dmg")
        if writable:
            disk.chmod(0o600)
        yield disk


def stage_disk(folder, target):
    """Copy once, preserving large holes and computing the uncompressed checksum."""
    digest = hashlib.sha256()
    with image.disk_stream(folder) as src, target.open("xb", buffering=0) as dst:
        if hasattr(fcntl, "F_NOCACHE"):
            fcntl.fcntl(dst, fcntl.F_NOCACHE, 1)
        for data in iter(lambda: src.read(4 << 20), b""):
            digest.update(data)
            if not data.strip(b"\0"):
                dst.seek(len(data), os.SEEK_CUR)
                continue
            view = memoryview(data)
            while view:
                count = dst.write(view)
                if not count:
                    raise OSError("Short write while staging VM disk")
                view = view[count:]
        dst.truncate(src.tell())
        os.fchmod(dst.fileno(), 0o400)
        os.fsync(dst.fileno())
        return src.tell(), "sha256:" + digest.hexdigest()


def compress(folder, *, encoding="ULFO"):
    """Package a stopped, newly provisioned ASIF in the installer's private staging area."""
    if encoding not in image.COMPRESSION_FORMATS.values():
        raise ValueError("Unknown compression format")
    result = folder.parent / "compact"
    result.mkdir(mode=0o700)
    archive = result / "disk.dmg"
    with image.disk_stream(folder) as source:
        size = os.fstat(source.fileno()).st_size
        if source.read(4) != b"shdw":
            raise ValueError("The UI-test disk must be an Apple sparse image")
    # Compress the APFS container in bulk. Disk Utility's folder importer is
    # very slow with large sparse files. ULFO keeps random guest reads fast.
    capacity = max(256 << 20, (size + size // 10 + 4095) & ~4095)
    if shutil.disk_usage(folder).free < size:
        raise ValueError(f"Staging needs {size / 1e9:.1f} GB of free temporary space.")
    print("Staging the sparse disk for compression", flush=True)
    with tempfile.TemporaryDirectory(dir=folder.parent) as work:
        scratch = Path(work) / "packing.asif"
        diskutil("image", "create", "blank", "--format", "ASIF", "--fs", "APFS",
                 "--size", str(capacity), "--volumeName", "Mac Build Tools Base", scratch)
        with private_volume(scratch, creating=True) as volume:
            length, digest = stage_disk(folder, volume / "disk.img")
        if length != size:
            raise ValueError("The VM disk size changed while compressing")
        if shutil.disk_usage(folder).free < scratch.stat().st_blocks * 512:
            raise ValueError("Insufficient free space for the compressed archive.")
        print("Compressing the base with Disk Utility", flush=True)
        diskutil("image", "create", "from", "--format", encoding, scratch, archive, timeout=7200)
    archive.chmod(0o400)
    print("Verifying the entire disk inside the compressed base", flush=True)
    with mounted_disk(archive) as disk, image.disk_stream(disk.parent) as stream:
        image.check_piece(stream, size, digest)
        if stream.read(1):
            raise ValueError("Unexpected trailing disk data")
    for name in ("manifest.json", "config.json", "nvram.bin"):
        with image.regular(folder / name) as stream:
            image.clone_file(stream, result / name, 0o400)
    return result, digest
