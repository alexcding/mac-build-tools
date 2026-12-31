"""Private Tart tools and a verified, read-only macOS image for disposable tests."""
import contextlib
import ctypes
import errno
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
    return Path.home() / "Library/Application Support/MacBuildTools/Tools"


def folder_file():
    return tools().parent / "vm-folder"


def library():
    """Where the person keeps VM images. Nothing is assumed: None until they choose, and while it is gone."""
    with contextlib.suppress(OSError, UnicodeDecodeError):
        folder = Path(folder_file().read_text().strip("\n"))
        if folder.is_absolute() and folder.is_dir():
            return folder
    return None


def choose_library(folder):
    folder = Path(folder).expanduser().resolve()
    if not folder.is_dir() or not os.access(folder, os.W_OK | os.X_OK):
        raise ValueError("Choose a folder you can write to for VM images.")
    save(folder_file(), str(folder))
    return folder


def default_image():
    folder = library()
    if folder is None:
        raise ValueError("Choose a folder for VM images first, in Tart VM or with: mbt vm folder FOLDER")
    return image.library_image(folder)


def save(file, text):
    file.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=file.parent, delete=False) as out:
        out.write(text)
    os.replace(out.name, file)


def choice_file():
    return tools().parent / "vm-image"


def selected_image():
    """The image for macOS tests. A choice that is gone falls back to the standard one."""
    default = default_image()
    try:
        name = choice_file().read_text().strip()
        if name and "/" not in name and not name.startswith(".") and (default.parent / name).is_dir():
            return default.parent / name
    except (OSError, UnicodeDecodeError):
        pass
    return default


def named_image(name):
    folder = default_image().parent
    if name not in (item["name"] for item in images()):
        raise ValueError(f"No image named {name} in {folder}.")
    return folder / name


def select_image(name):
    save(choice_file(), named_image(name).name)


def images():
    if library() is None:
        return []
    default, chosen = default_image(), selected_image()
    names = other_templates(default)
    with contextlib.suppress(OSError, ValueError):
        if inspect_image(default):
            names.insert(0, default.name)
    result = []
    for name in names:
        folder, ios, xcode = default.parent / name, False, None
        with contextlib.suppress(OSError, ValueError):
            ios = (image.runtime_info(folder) or {}).get("platform") == "iOS"
        # Only the prepared image says what it holds.
        with contextlib.suppress(OSError, ValueError, KeyError):
            image.local_receipt(folder)
            xcode = "27.3"
        result.append(dict(name=name, path=str(folder), bytes=inspect_image(folder), ios=ios, mac=folder == chosen, xcode=xcode,
                           added=folder.stat().st_birthtime,
                           iosTests=ios and name == "iOS.nosync"))
    return result


def add_image(source):
    """Clone a shut-down Tart Mac into the library, read-only. APFS shares its storage with the original."""
    kept = default_image().parent
    source = Path(os.path.abspath(source))
    name = source.name.removesuffix(".nosync")
    if source.is_symlink() or not source.is_dir():
        raise ValueError("Choose the folder of a Tart VM.")
    if not name or name.startswith(".") or not name.isprintable() or len(name) > 80:
        raise ValueError("Rename the VM folder first. Use a short, plain name.")
    target = kept / (name + ".nosync")
    if os.path.lexists(target):
        raise FileExistsError(f"An image named {name} is already in the list.")
    if any(os.path.lexists(source / part) for part in ("state.vzvmsave", "overlay.asif")):
        raise ValueError("Shut down this VM first. Suspended VMs can’t be added.")
    try:
        metadata = image.regular(source / "config.json")
    except FileNotFoundError:
        raise ValueError("Choose the folder of a Tart VM. It contains config.json, nvram.bin and a disk.") from None
    with metadata, tempfile.TemporaryDirectory(dir=kept, prefix=".adding-") as tmp:
        try:
            # Tart holds a write lock on this file while the VM runs.
            fcntl.lockf(metadata, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("Shut down this VM first.") from None
        staged = Path(tmp) / "image"
        staged.mkdir(mode=0o700)
        parts = ["nvram.bin", image.disk_name(source)]
        parts += [part for part in ("manifest.json", "local-checksums.json", "runtime.asif") if os.path.lexists(source / part)]
        try:
            image.clone_file(metadata, staged / "config.json", 0o400)
            for part in parts:
                with image.regular(source / part) as stream:
                    image.clone_file(stream, staged / part, 0o400)
        except OSError as error:
            if error.errno == errno.EXDEV:
                raise ValueError("Move this VM to this Mac’s own disk first. Images can’t run from another drive.") from None
            raise
        inspect_image(staged)
        if image.libc.renamex_np(os.fsencode(staged), os.fsencode(target), image.RENAME_EXCL):
            raise OSError(ctypes.get_errno(), "Could not add the image. Nothing was replaced.")
    if not any(item["mac"] for item in images()):
        select_image(target.name)
    return target.name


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


def status(folder=None):
    """Of one image, or with none given of the one chosen for macOS tests."""
    if folder is None and library() is not None:
        folder = selected_image()
    tool = tart_path()
    supported = (platform.system() == "Darwin" and platform.machine() == "arm64" and
                 int(platform.mac_ver()[0].split(".")[0]) >= 27)
    state = dict(version=1, supported=supported, tart=str(tool) if tool else None,
                 template=str(folder) if folder else None, folder=str(library() or "") or None, templateBytes=0, tartBytes=TART_BYTES,
                 downloadBytes=TEMPLATE_BYTES, requiredFreeBytes=REQUIRED_FREE,
                 downloadPercent=download_percent(), issue=None, otherTemplates=other_templates(folder) if folder else [],
                 canInstallRuntime=False, iosRuntimeBytes=0, agentDesktop=True)
    if folder is None:
        return state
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
    if shutil.disk_usage(folder.parent).free < REQUIRED_FREE:
        raise ValueError("Allow 135 GB of temporary space for download and compression.")
    image.pull(folder.parent, folder, ui_only=True, compact="fast", progress=progress)
