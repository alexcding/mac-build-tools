"""Local storage policy for one native Xcode runner. Never read paths from a job."""
import contextlib
import os
from pathlib import Path
import re
import shutil
import stat
import uuid

import runner_wire as wire

KEYS = ("sessions", "derived", "products", "intermediates", "modules", "compilation",
        "checkouts", "packages", "cache", "home", "temp", "staging", "archives", "exports",
        "results", "xcode")


# Paths must be absolute. This marker distinguishes a removed row from a
# visible default in the single settings file shared with the Mac app.
REMOVED = "removed"
OPTIONAL = {"archives", "exports"}


def read(base):
    values = wire.load(base / "locations.json")
    if not isinstance(values, dict) or set(values) - set(KEYS):
        raise ValueError("Invalid runner locations. Review Disposable Locations in Mac Build Tools.")
    return values


def directory(key, value):
    if not isinstance(value, str) or not Path(value).is_absolute() or "\0" in value or "\n" in value:
        raise ValueError(f"Choose an absolute folder for {key}.")
    path = Path(value).resolve()
    if key == "xcode":
        if path.suffix != ".app" or not os.access(path / "Contents/Developer/usr/bin/xcodebuild", os.X_OK):
            raise ValueError("Select an installed Xcode application.")
    elif not path.is_dir() or not os.access(path, os.W_OK | os.X_OK):
        raise ValueError(f"Runner folder unavailable for {key}. Check Locations on this Mac.")
    return path


def configure(base, options):
    changes = {key: getattr(options, key) for key in KEYS if getattr(options, key) is not None}
    values = {} if options.reset else read(base)
    for key, value in changes.items():
        if value == "default":
            values.pop(key, None)
        elif value == REMOVED:
            values[key] = REMOVED
        else:
            values[key] = str(directory(key, str(Path(value).expanduser().absolute())))
    if changes or options.reset:
        wire.prepare(base)
        wire.save(base / "locations.json", values)
    defaults = {
        "sessions": base / "Host/Sessions.noindex",
        "derived": "Session/DerivedData", "products": "DerivedData/Build/Products",
        "intermediates": "DerivedData/Build/Intermediates.noindex",
        "modules": "DerivedData/ModuleCache.noindex",
        "compilation": "DerivedData/CompilationCache.noindex",
        "checkouts": "Session/SourcePackages", "packages": "Session/PackageCache",
        "cache": "Session/Caches", "home": "Session/home", "temp": "Session/tmp",
        "staging": "Session/Install", "archives": "Session/Archives", "exports": "Session/Exports",
        "results": Path.home() / "Library/Developer/TestRelay/Results", "xcode": "System selection",
    }
    for key in KEYS:
        setting = values[key] if key in values else f"default ({defaults[key]})"
        if setting == REMOVED:
            setting = "disabled" if key in OPTIONAL else f"managed ({defaults[key]})"
        print(f"{key}\t{setting}")


def result_parent(base, explicit):
    if explicit is not None:
        return explicit.expanduser()
    value = read(base).get("results")
    if value is not None and value != REMOVED:
        return directory("results", value)
    return Path.home() / "Library/Developer/TestRelay/Results"


def host_settings(folder):
    values = read(folder.parent)
    settings = {key: directory(key, value) for key, value in values.items()
                if key != "results" and value != REMOVED}
    # Never let a removed home, cache or build setting inherit a real user directory.
    for key in OPTIONAL:
        if values.get(key) == REMOVED:
            settings[key] = None
    return settings


def cleanup(journal):
    """Recover exact job directories, never sweep a user-selected parent by glob."""
    if not journal.exists():
        return
    records = wire.load(journal)
    for entry in reversed(records):
        path = Path(entry["path"])
        if (not path.is_absolute() or not re.fullmatch(r"mc-[a-f0-9]{32}\.noindex", path.name)
                or path.parent.resolve() != path.parent):
            raise ValueError("Invalid cleanup record. Check the test host.")
        try:
            info = path.lstat()
        except FileNotFoundError:
            # Keep a recovery record if an external volume is disconnected.
            if not path.parent.is_dir():
                raise ValueError("Reconnect the runner storage to finish cleanup.")
            continue
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
                or info.st_ino != entry["inode"] or info.st_birthtime != entry["birth"]):
            raise ValueError("Session folder changed. Refusing to remove it.")
        shutil.rmtree(path)
    journal.unlink()


@contextlib.contextmanager
def session(parent, overrides, journal, key=None):
    # Each run has a journal of its own, and holds it until every volume is clean.
    cleanup(journal)
    roots = {}
    records = []
    # The same path each time for the same project lets Xcode reuse what it compiled. Runs at the same time have different keys.
    name = "mc-" + (key or uuid.uuid4().hex) + ".noindex"

    def allocate(folder):
        if folder not in roots:
            root = folder / name
            root.mkdir(mode=0o700)
            try:
                info = root.lstat()
                records.append(dict(path=str(root), inode=info.st_ino, birth=info.st_birthtime))
                wire.save(journal, records)
            except BaseException:
                # No code has run in it yet. Never leave a directory behind
                # if the recovery file could not be written.
                root.rmdir()
                raise
            roots[folder] = root
        return roots[folder]

    try:
        root = allocate(parent.resolve(strict=True))
        paths = {}
        for key, folder in overrides.items():
            if key in OPTIONAL and folder is None:
                paths[key] = None
            elif key not in ("sessions", "xcode", "results"):
                if directory(key, str(folder)) != folder:
                    raise ValueError(f"Runner folder changed for {key}.")
                paths[key] = allocate(folder)
        yield Layout(root, paths, overrides.get("xcode"))
    finally:
        cleanup(journal)


class Layout:
    """An override always selects a parent. Actual paths remain private to this run."""
    def __init__(self, root, paths=None, xcode=None):
        folders = paths or {}
        self.root = root
        self.xcode = xcode
        self.derived = folders.get("derived", root) / "DerivedData"
        self.products = folders.get("products", self.derived / "Build") / "Products"
        self.intermediates = folders.get("intermediates", self.derived / "Build") / "Intermediates.noindex"
        self.modules = folders.get("modules", self.derived) / "ModuleCache.noindex"
        self.compilation = folders.get("compilation", self.derived) / "CompilationCache.noindex"
        self.checkouts = folders.get("checkouts", root) / "SourcePackages"
        self.packages = folders.get("packages", root) / "PackageCache"
        self.cache = folders.get("cache", root) / "Caches"
        self.home = folders.get("home", root) / "home"
        self.temp = folders.get("temp", root) / "tmp"
        self.staging = folders.get("staging", root) / "Install"
        self.archives = None if folders.get("archives", root) is None else folders.get("archives", root) / "Archives"
        self.exports = None if folders.get("exports", root) is None else folders.get("exports", root) / "Exports"

    def settings(self):
        settings = {
            "SYMROOT": self.products,
            "OBJROOT": self.intermediates,
            "DSTROOT": self.staging,
            "SHARED_PRECOMPS_DIR": self.intermediates / "PrecompiledHeaders",
            "CACHE_ROOT": self.cache / "Xcode",
            "CCHROOT": self.cache / "Xcode",
            "MODULE_CACHE_DIR": self.modules,
            "CLANG_MODULE_CACHE_PATH": self.modules,
            "SWIFT_MODULECACHE_PATH": self.modules,
            "COMPILATION_CACHE_CAS_PATH": self.compilation,
            "SDK_STAT_CACHE_DIR": self.derived,
            "INDEX_DATA_STORE_DIR": self.derived / "Index.noindex/DataStore",
            "TESTRELAY_ARCHIVES": self.archives,
            "TESTRELAY_EXPORTS": self.exports,
        }
        return {key: value for key, value in settings.items() if value is not None}
