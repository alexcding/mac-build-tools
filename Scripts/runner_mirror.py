"""One copy of each repository on the test Mac, so a run sends only what differs from it.

The copy is an archive, never an unpacked tree. A run unpacks it like any upload, with the same checks.
"""
import contextlib
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import tarfile
import tempfile
import threading
import uuid

import prepare_image
import runner_wire as wire

MAX_INDEX = 32 << 20
MAX_FILES = 100000


def repository(root):
    """The same for every worktree of a repository, and says nothing about its name or place."""
    shared = root
    with contextlib.suppress(OSError, sp.SubprocessError):
        shared = Path(sp.check_output(["/usr/bin/git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
                                      cwd=root, text=True, timeout=5, stderr=sp.DEVNULL).strip())
    return wire.digest(os.fsencode(Path(shared).resolve()))[:32]


def valid_key(key):
    if not isinstance(key, str) or not re.fullmatch("[a-f0-9]{32}", key):
        raise ValueError("Invalid test request.")
    return key


def identity(archive, item):
    if item.isfile():
        digest = hashlib.sha256()
        with archive.extractfile(item) as data:
            while block := data.read(1 << 20):
                digest.update(block)
        return f"{'x' if item.mode & 0o111 else 'f'}{digest.hexdigest()}"
    return "l" + item.linkname if item.issym() else "d"


def index(stream):
    stream.seek(0)
    with tarfile.open(fileobj=stream, mode="r|gz") as archive:
        return {item.name: identity(archive, item) for item in archive}


def packed(value):
    return gzip.compress(json.dumps(value).encode(), 1)


def unpacked(data):
    with gzip.GzipFile(fileobj=io.BytesIO(data)) as stream:
        text = stream.read(MAX_INDEX + 1)
    if len(text) > MAX_INDEX:
        raise ValueError("Too many files to mirror.")
    return json.loads(text)


def copy(source, target, wanted):
    for item in source:
        if item.name in wanted:
            if item.isfile():
                with source.extractfile(item) as data:
                    target.addfile(item, data)
            else:
                target.addfile(item)


def difference(stream, names, output):
    """The named files of a full archive, as an archive of their own."""
    stream.seek(0)
    with tarfile.open(fileobj=stream, mode="r|gz") as source, tarfile.open(fileobj=output, mode="w:gz", compresslevel=6) as target:
        copy(source, target, names)


class Mirror:
    """Works on a clone of the copy, so runs of one repository can bring it up to date at the same time."""
    def __init__(self, folder, lock=None):
        self.home, self.folder = folder, folder / ("Copy-" + uuid.uuid4().hex)
        self.lock = lock or contextlib.nullcontext()
        self.archive, self.names = self.folder / "copy.tar.gz", self.folder / "index.json"

    def __enter__(self):
        wire.prepare(self.home)
        wire.prepare(self.folder)
        with self.lock, contextlib.suppress(OSError):
            for name in ("copy.tar.gz", "index.json"):
                with prepare_image.regular(self.home / name) as stream:
                    prepare_image.clone_file(stream, self.folder / name, 0o600)
        return self

    def __exit__(self, *_):
        shutil.rmtree(self.folder, ignore_errors=True)

    def index(self):
        with contextlib.suppress(OSError, ValueError):
            saved = json.loads(self.names.read_text())
            if self.archive.stat().st_size == saved["size"]:
                return saved["files"]
        return {}

    def missing(self, wanted):
        if (not isinstance(wanted, dict) or not 0 < len(wanted) <= MAX_FILES
                or not all(isinstance(value, str) for value in wanted.values())):
            raise ValueError("Invalid project list.")
        held = self.index()
        return [name for name, value in wanted.items() if held.get(name) != value]

    def merge(self, wanted, missing, changes, output, limit):
        """Write the sender's exact project to output, then keep it as the new copy."""
        fresh = set(missing)
        kept = set(wanted) - fresh
        seen = {}
        with tarfile.open(fileobj=output, mode="w:gz", compresslevel=1) as target:
            for stream, names in ((changes, fresh), (self.archive if kept else None, kept)):
                if not stream or not names:
                    continue
                if isinstance(stream, Path):
                    source = tarfile.open(stream, mode="r|gz")
                else:
                    stream.seek(0)
                    source = tarfile.open(fileobj=stream, mode="r|gz")
                with source:
                    copy(source, target, names)
                if output.tell() > limit:
                    raise ValueError("Transfer too large.")
        output.flush()
        # Read back what a run will use. A damaged copy is dropped, and the next run sends everything.
        seen = index(output)
        if seen != wanted:
            with self.lock:
                (self.home / "index.json").unlink(missing_ok=True)
                (self.home / "copy.tar.gz").unlink(missing_ok=True)
            raise ValueError("The copy on the other Mac was damaged and has been removed. Run it again.")
        size = output.seek(0, os.SEEK_END)
        output.seek(0)
        with tempfile.NamedTemporaryFile(dir=self.folder, delete=False) as part:
            shutil.copyfileobj(output, part, 1 << 20)
        with self.lock:
            wire.prepare(self.home)
            (self.home / "index.json").unlink(missing_ok=True)
            os.replace(part.name, self.home / "copy.tar.gz")
            wire.save(self.home / "index.json", dict(size=size, files=wanted))


def delete(*folders):
    """Behind whoever asked. One cut short is finished at the next start."""
    if folders:
        threading.Thread(target=lambda: [shutil.rmtree(folder, ignore_errors=True) for folder in folders], daemon=True).start()


class Kept:
    """What stays between runs: each paired Mac's copies and compile caches, one folder for each repository."""
    def __init__(self, folder, lock=None):
        self.folder, self.lock = folder, lock or contextlib.nullcontext()
        self.gone = folder.with_name("Removed.noindex")
        # What an earlier start was still deleting.
        delete(*self.gone.glob("*"))
        for left in folder.glob("*/*/Copy-*"):
            shutil.rmtree(left, ignore_errors=True)

    def place(self, client, key):
        folder = self.folder / client / key
        wire.prepare(self.folder)
        wire.prepare(folder.parent)
        wire.prepare(folder)
        return folder

    def entries(self):
        """Each repository's folder, and each of its build folders, whose size was taken as it was kept."""
        found = []
        for folder in self.folder.glob("*/*"):
            if folder.is_symlink() or not folder.is_dir():
                continue
            size, used = 0, 0
            for place, inside, files in os.walk(folder):
                for name in [part for part in inside if part.startswith("Warm-")]:
                    inside.remove(name)
                    with contextlib.suppress(OSError, ValueError, KeyError):
                        state = wire.load(folder / name / "state.json")
                        found.append((float(state["used"]), int(state["size"]), folder / name))
                        # Its builds go before it does, as removing it takes them along.
                        used = max(used, found[-1][0] + 1)
                for path in [place, *(os.path.join(place, name) for name in files)]:
                    with contextlib.suppress(OSError):
                        info = os.lstat(path)
                        size += info.st_blocks * 512
                        used = max(used, info.st_mtime)
            found.append((used, size, folder))
        return sorted(found, key=lambda entry: entry[0])

    def usage(self):
        entries = self.entries()
        return dict(bytes=sum(size for _, size, _ in entries), projects=sum(folder.parent.parent == self.folder for _, _, folder in entries))

    def prune(self, limit, using=lambda: ()):
        """Removes what was used longest ago. using tells the repositories' folders that a run has now."""
        entries = self.entries()
        total = sum(size for _, size, _ in entries)
        for _, size, folder in entries:
            if total <= limit:
                break
            with self.lock:
                if not folder.exists() or {folder, folder.parent} & set(using()):
                    continue
                gone = self.aside(folder)
            shutil.rmtree(gone, ignore_errors=True)
            total -= size

    def aside(self, folder):
        """Out of a new run's way at once. Deleting it can take minutes."""
        wire.prepare(self.gone)
        gone = self.gone / uuid.uuid4().hex
        with contextlib.suppress(FileNotFoundError):
            os.rename(folder, gone)
        return gone

    def clear(self, client=None, key=None):
        with self.lock:
            gone = self.aside(self.folder / client / key if key else self.folder / client if client else self.folder)
        delete(gone)
