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
    def __init__(self, folder):
        self.folder = folder
        self.archive, self.names = folder / "copy.tar.gz", folder / "index.json"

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
            shutil.rmtree(self.folder, ignore_errors=True)
            raise ValueError("The copy on the other Mac was damaged and has been removed. Run it again.")
        wire.prepare(self.folder)
        size = output.seek(0, os.SEEK_END)
        output.seek(0)
        with tempfile.NamedTemporaryFile(dir=self.folder, delete=False) as part:
            shutil.copyfileobj(output, part, 1 << 20)
        self.names.unlink(missing_ok=True)
        os.replace(part.name, self.archive)
        wire.save(self.names, dict(size=size, files=wanted))


class Kept:
    """What stays between runs: each paired Mac's copies and compile caches, one folder for each repository."""
    def __init__(self, folder):
        self.folder = folder

    def place(self, client, key):
        folder = self.folder / client / key
        wire.prepare(self.folder)
        wire.prepare(folder.parent)
        wire.prepare(folder)
        return folder

    def entries(self):
        found = []
        for folder in self.folder.glob("*/*"):
            if folder.is_symlink() or not folder.is_dir():
                continue
            size, used = 0, 0
            for path in [folder, *folder.rglob("*")]:
                with contextlib.suppress(OSError):
                    info = path.lstat()
                    size += info.st_blocks * 512
                    used = max(used, info.st_mtime)
            found.append((used, size, folder))
        return sorted(found, key=lambda entry: entry[0])

    def usage(self):
        entries = self.entries()
        return dict(bytes=sum(size for _, size, _ in entries), projects=len(entries))

    def prune(self, limit, using=()):
        """Removes what was used longest ago. The copies of the clients in using may be in use now."""
        entries = self.entries()
        total = sum(size for _, size, _ in entries)
        for _, size, folder in entries:
            if total <= limit:
                break
            if folder.parent.name in using:
                continue
            shutil.rmtree(folder, ignore_errors=True)
            total -= size

    def clear(self, client=None):
        shutil.rmtree(self.folder / client if client else self.folder, ignore_errors=True)
