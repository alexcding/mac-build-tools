"""Private Tart tools and a verified, read-only macOS image for disposable tests."""
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import stat
import subprocess as sp
import tempfile

if __package__:
    from . import prepare_image as image
else:
    import prepare_image as image

TART_VERSION = "2.43.0"
TART_URL = f"https://github.com/openai/tart/releases/download/{TART_VERSION}/tart.tar.gz"
TART_SHA256 = "5816bc7d7c292bea1255a0f6a394d3765b07fe776ed899cf8e8de4459a2c1411"
TART_BYTES = 23_602_304
TART_REQUIREMENT = ('=anchor apple generic and identifier "com.github.cirruslabs.tart" '
                    'and certificate leaf[subject.OU] = "9M2P8L4D89"')
TEMPLATE_BYTES = 70_270_657_877
REQUIRED_FREE = 135_000_000_000


def tools():
    return Path.home() / "Library/Application Support/TestRelay/Tools"


def default_image():
    return image.library_image(Path.home() / "Documents/TestRelay/VMs")


def tart_path():
    # Never execute a tool supplied by the project we are about to validate.
    candidates = [tools() / "tart.app/Contents/MacOS/tart",
                  Path("/opt/homebrew/bin/tart"), Path("/usr/local/bin/tart"),
                  Path("/Applications/tart.app/Contents/MacOS/tart")]
    return next((p for p in candidates if p.is_file() and os.access(p, os.X_OK)), None)


def install_tart():
    root = tools()
    if os.path.lexists(root) or tart_path():
        raise FileExistsError("Tart or its installation folder already exists. Nothing was replaced.")
    root.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root.parent, prefix=".tart-") as tmp:
        archive = Path(tmp) / "tart.tar.gz"
        sp.run(["/usr/bin/curl", "-q", "--proto", "=https", "--proto-redir", "=https",
                "--location", "--fail", "--silent", "--show-error", "--max-time", "300",
                "--max-filesize", str(TART_BYTES), "--output", archive, TART_URL], check=True)
        if (archive.stat().st_size != TART_BYTES or
                hashlib.sha256(archive.read_bytes()).hexdigest() != TART_SHA256):
            raise ValueError("Tart download did not match the pinned release.")
        bundle = Path(tmp) / "Tools"
        bundle.mkdir()
        sp.run(["/usr/bin/tar", "-xzf", archive, "-C", bundle], check=True)
        app = bundle / "tart.app"
        sp.run(["/usr/bin/codesign", "--verify", "--strict", "-R", TART_REQUIREMENT, app], check=True)
        version = sp.check_output([app / "Contents/MacOS/tart", "--version"], text=True, timeout=10)
        if version.strip() != TART_VERSION:
            raise ValueError("Unexpected Tart version.")
        if image.libc.renamex_np(os.fsencode(bundle), os.fsencode(root), image.RENAME_EXCL):
            raise OSError(ctypes.get_errno(), "Could not publish Tart. No installation was replaced.")


def inspect_image(folder):
    if not folder.is_absolute() or folder.is_symlink() or not folder.is_dir():
        raise ValueError("Select a standalone, local Mac VM folder.")
    if any(os.path.lexists(folder / name) for name in ("state.vzvmsave", "overlay.asif")):
        raise ValueError("Shut down the template and use an independent disk.")
    with image.regular(folder / "config.json") as metadata:
        config = json.loads(metadata.read(65536))
        if (not isinstance(config, dict) or config.get("os") != "darwin" or
                config.get("arch") != "arm64" or config.get("version") != 1):
            raise ValueError("This template is not an Apple silicon macOS VM.")
    disk = image.disk_name(folder)
    size = 0
    files = ["config.json", "nvram.bin", disk]
    if image.runtime_info(folder):
        files.append("runtime.asif")
    for name in files:
        with image.regular(folder / name) as src:
            info = os.fstat(src.fileno())
            if not info.st_size or info.st_mode & (stat.S_IWUSR | stat.S_IWGRP | stat.S_IWOTH):
                raise ValueError(f"Expected a nonempty read-only {name}.")
            size += info.st_blocks * 512
    return size


def download_percent():
    # Only the lock holder is installing. Ignore stale output after a crash
    # and expose only Tart's numeric progress, never the raw download log.
    try:
        with image.regular(tools().parent / "setup.lock") as stream:
            try:
                fcntl.flock(stream, fcntl.LOCK_SH | fcntl.LOCK_NB)
                return None
            except BlockingIOError:
                stream.seek(max(0, os.fstat(stream.fileno()).st_size - 4096))
                for line in reversed(stream.read(4096).splitlines()):
                    if line.endswith(b"%") and line[:-1].isdigit() and len(line) <= 4 and int(line[:-1]) <= 100:
                        return int(line[:-1])
    except OSError:
        pass
    return None


def other_templates(default):
    """Offer only completed read-only images in the user's existing library."""
    try:
        entries = list(default.parent.iterdir())
    except OSError:
        return []
    names = []
    for path in entries:
        if (path == default or path.name.startswith(".") or path.suffix != ".nosync"
                or not path.name.isprintable()):
            continue
        try:
            if inspect_image(path) > 0:
                names.append(path.name)
        except (OSError, ValueError):
            continue
    return sorted(names, key=str.casefold)


def status(folder):
    tool = tart_path()
    supported = (platform.system() == "Darwin" and platform.machine() == "arm64" and
                 int(platform.mac_ver()[0].split(".")[0]) >= 27)
    state = dict(version=1, supported=supported, tart=str(tool) if tool else None,
                 template=str(folder), templateBytes=0, tartBytes=TART_BYTES,
                 downloadBytes=TEMPLATE_BYTES, requiredFreeBytes=REQUIRED_FREE,
                 downloadPercent=download_percent(), issue=None, otherTemplates=other_templates(folder),
                 canInstallRuntime=False, iosRuntimeBytes=0, agentDesktop=True)
    try:
        folder.lstat()
    except FileNotFoundError:
        pass
    except OSError as exc:
        state["issue"] = str(exc)
    else:
        try:
            state["templateBytes"] = inspect_image(folder)
        except (ValueError, OSError) as exc:
            state["issue"] = str(exc)
    ios = folder.with_name("iOS.nosync")
    try:
        if ((ios.name in state["otherTemplates"] or (folder == ios and state["templateBytes"])) and
                (image.runtime_info(ios) or {}).get("platform") == "iOS"):
            state["iosRuntimeBytes"] = (ios / "runtime.asif").lstat().st_blocks * 512
        elif (state["templateBytes"] and not os.path.lexists(ios) and
              image.disk_name(folder) == "disk.dmg" and not image.runtime_info(folder)):
            image.payload_digest(image.local_receipt(folder))
            state["canInstallRuntime"] = True
    except (ValueError, OSError):
        pass  # Third-party images can still run their own tests.
    return state


def configure_tart():
    path = tart_path()
    if not path:
        raise ValueError("Install Tart before preparing or starting a VM.")
    os.environ["PATH"] = f"{path.parent}:/usr/bin:/bin:/usr/sbin:/sbin"
    os.environ.update(TART_NO_AUTO_PRUNE="1", TART_NO_TELEMETRY="1")


def install_template(progress=None):
    folder = default_image()
    if os.path.lexists(folder):
        raise FileExistsError(f"A template already exists at {folder}. Nothing was replaced.")
    if not status(folder)["supported"]:
        raise ValueError("The Xcode 27.3 template requires Apple silicon and macOS 27 or later.")
    configure_tart()
    folder.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if shutil.disk_usage(folder.parent).free < REQUIRED_FREE:
        raise ValueError("Allow 135 GB of temporary space for download and compression.")
    image.pull(folder.parent, folder, ui_only=True, compact="fast", progress=progress)
