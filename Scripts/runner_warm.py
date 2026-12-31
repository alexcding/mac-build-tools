"""The build folders of a project between its runs, so the next one builds only what changed.

They are moved into a run and back, never copied: Xcode builds everything again for a file with a new inode.
"""
import contextlib
import filecmp
import os
from pathlib import Path
import shutil
import stat
import subprocess as sp
import tempfile
import time
import uuid

import runner_wire as wire

PARTS = ("project", "DerivedData", "SourcePackages", "PackageCache", "Caches")
# What a build only downloads. It is the same in any folder, so a run with no folders yet begins with a clone of it.
DOWNLOADS = ("SourcePackages", "Caches/cargo/registry", "Caches/cargo/git")
# Kept only while the disk has this much left.
SPARE = 15 << 30


def toolchain(xcode=None):
    """Changes with each Xcode, whose build folders another cannot use."""
    with contextlib.suppress(OSError, sp.SubprocessError):
        folder = str(xcode / "Contents/Developer") if xcode else sp.check_output(["/usr/bin/xcode-select", "-p"], text=True, timeout=5).strip()
        return folder + " " + wire.digest((Path(folder).parent / "version.plist").read_bytes())[:16]
    return ""


def real(path):
    """Whether a folder is there, and is no link to another."""
    try:
        return stat.S_ISDIR(path.lstat().st_mode)
    except OSError:
        return False


def remove(path):
    if real(path):
        shutil.rmtree(path)
    else:
        path.unlink(missing_ok=True)


def clone(source, target):
    """An APFS clone, which takes no room until one of the two changes."""
    target.parent.mkdir(parents=True, exist_ok=True)
    return sp.run(["/bin/cp", "-cRp", str(source), str(target)], stdin=sp.DEVNULL, capture_output=True).returncode == 0


def names(folder):
    return {str(path.relative_to(folder)): real(path) for path in folder.rglob("*")}


def update(fresh, project, before):
    """Make project hold what was sent. What is the same is left alone, so a build sees only the changes."""
    now = names(fresh)
    for name in sorted(set(before) - set(now), reverse=True):
        path = project / name
        # Something a build made may be in a folder that was sent.
        if all(real(parent) for parent in path.parents if parent.is_relative_to(project)):
            if real(path):
                with contextlib.suppress(OSError):
                    path.rmdir()
            else:
                path.unlink(missing_ok=True)
    for name, folder in sorted(now.items()):
        source, target = fresh / name, project / name
        if folder:
            if not real(target):
                remove(target)
                target.mkdir(mode=0o700)
            continue
        if source.is_symlink():
            if target.is_symlink() and os.readlink(target) == os.readlink(source):
                continue
        elif target.is_file() and not target.is_symlink():
            if (target.stat().st_mode & 0o111) == (source.stat().st_mode & 0o111) and filecmp.cmp(source, target, shallow=False):
                continue
        if real(target):
            remove(target)
        os.replace(source, target)
    shutil.rmtree(fresh)
    for name in strays(project) - set(now):
        remove(project / name)
    return sorted(now)


def strays(project):
    """Every file there that Git does not ignore. One that was not sent was left by a test, and could make the next one pass."""
    with tempfile.TemporaryDirectory() as empty:
        env = {"PATH": "/usr/bin:/bin", "HOME": empty, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CEILING_DIRECTORIES": str(project.parent)}
        sp.run(["/usr/bin/git", "init", "-q", "--bare", empty], env=env, check=True, capture_output=True, timeout=30)
        listed = sp.run(["/usr/bin/git", "--git-dir", empty, "--work-tree", str(project), "-c", "core.bare=false", "ls-files", "-z",
                         "--others", "--exclude-standard"], cwd=project, env=env, check=True, capture_output=True, timeout=120).stdout
    # A repository inside it is listed as a folder.
    return {os.fsdecode(name).rstrip("/") for name in listed.split(b"\0") if name}


class Warm:
    def __init__(self, folder, xcode=None):
        self.folder, self.state = folder, folder / "state.json"
        # What was built names its folder in full, so folders that were moved begin afresh.
        self.tools = (tools := toolchain(xcode)) and tools + " " + str(folder)
        self.failed = 0
        self.downloads = folder.parent / "Downloads.noindex"

    def seed(self, root):
        """Give a run that starts afresh what another run of the project has downloaded."""
        for part in DOWNLOADS:
            if real(self.downloads / part) and not clone(self.downloads / part, root / part):
                shutil.rmtree(root / part, ignore_errors=True)
        with contextlib.suppress(OSError, ValueError, KeyError):
            origin = wire.load(self.downloads / "origin.json")["root"]
            packages = root / "SourcePackages"
            # Swift packages name their own folder in these.
            for path in [packages / "workspace-state.json", *packages.glob("checkouts/*/.git/config"),
                         *packages.glob("checkouts/*/.git/objects/info/alternates")]:
                if path.is_file() and not path.is_symlink():
                    text = path.read_text()
                    for old, new in ((origin, str(root)), (origin.replace("/", "\\/"), str(root).replace("/", "\\/"))):
                        text = text.replace(old, new)
                    path.write_text(text)

    def share(self, root):
        with contextlib.suppress(OSError):
            if real(self.downloads) and time.time() - self.downloads.stat().st_mtime < 86400:
                return
            fresh = self.downloads.with_name("Copy-" + uuid.uuid4().hex)
            wire.prepare(fresh)
            for part in DOWNLOADS:
                if real(root / part) and not clone(root / part, fresh / part):
                    shutil.rmtree(fresh, ignore_errors=True)
                    return
            wire.save(fresh / "origin.json", dict(root=str(root)))
            shutil.rmtree(self.downloads, ignore_errors=True)
            os.rename(fresh, self.downloads)

    def take(self, root):
        """Move the folders into a new run. Returns what was sent for them, or None to start afresh."""
        try:
            state = wire.load(self.state) if self.state.exists() else {}
            if not self.tools or state.get("tools") != self.tools or not real(self.folder / "project"):
                raise ValueError
            # Without this, folders lost on the way are never taken for whole ones.
            self.state.unlink()
            for part in PARTS:
                if real(self.folder / part):
                    os.rename(self.folder / part, root / part)
            self.failed = int(state.get("failed", 0))
            return list(state["files"])
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            shutil.rmtree(self.folder, ignore_errors=True)
            for part in PARTS:
                shutil.rmtree(root / part, ignore_errors=True)
            self.seed(root)
            return None

    def keep(self, root, files, built):
        """Move the folders back. Two builds in a row that failed end it, as the folders may be why."""
        failed = 0 if built else self.failed + 1
        shutil.rmtree(self.folder, ignore_errors=True)
        if not self.tools or failed > 1 or shutil.disk_usage(root).free < SPARE:
            return
        with contextlib.suppress(OSError):
            wire.prepare(self.folder)
            if built:
                self.share(root)
            shutil.rmtree(root / "DerivedData/Logs", ignore_errors=True)
            for part in PARTS:
                if real(root / part):
                    os.rename(root / part, self.folder / part)
            wire.save(self.state, dict(tools=self.tools, files=files, failed=failed, used=time.time(), size=size(self.folder)))


def size(folder):
    total = 0
    for place, _, files in os.walk(folder):
        for name in files:
            with contextlib.suppress(OSError):
                total += os.lstat(os.path.join(place, name)).st_blocks * 512
    return total
