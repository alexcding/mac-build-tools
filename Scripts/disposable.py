"""Explicit, one-way home snapshots for locally submitted tests only."""
import json
import fcntl
from pathlib import Path
import stat

if __package__:
    from . import prepare_image, runner_wire, runner_locations
else:
    import prepare_image
    import runner_wire
    import runner_locations


def sources(*, home=None, base=None):
    home = (home or Path.home()).resolve()
    state = (base or runner_wire.BASE).resolve()
    try:
        entries = json.loads((state / "mirror-mac.json").read_text())
    except FileNotFoundError:
        return []
    if not isinstance(entries, list) or not all(isinstance(s, str) for s in entries):
        raise ValueError("Invalid list of locations.")
    items = []
    for name in entries:
        path = home / name
        if (not name or Path(name).is_absolute() or path == home or ".." in Path(name).parts
                or path.resolve(strict=True) != path or not path.is_relative_to(home)
                or path.is_relative_to(state) or state.is_relative_to(path)):
            raise ValueError(f"Choose a file or folder inside your home without links: {name}")
        if any(path.is_relative_to(other) or other.is_relative_to(path) for other, _ in items):
            raise ValueError("Remove overlapping paths from the list of locations.")
        items.append((path, path.relative_to(home)))
    return items


def snapshot(items, destination):
    count = size = 0
    def visit(source, target):
        nonlocal count, size
        mode = source.lstat().st_mode
        if stat.S_ISDIR(mode):
            target.mkdir(mode=0o700)
            for child in source.iterdir():
                visit(child, target / child.name)
        elif stat.S_ISREG(mode):
            with prepare_image.regular(source) as stream:
                prepare_image.clone_file(stream, target, 0o700 if mode & 0o111 else 0o600)
            count += 1
            size += target.stat().st_size
        else:
            raise ValueError(f"Unsupported link or special file: {source}")
    for source, relative in items:
        if destination.resolve().is_relative_to(source):
            raise ValueError("A selected folder contains the temporary home. Choose a narrower folder.")
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        visit(source, target)
    return count, size


def check():
    items = sources()
    folder = runner_wire.BASE / "Local"
    runner_wire.prepare(folder)
    with (folder / "run.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("Wait for the local test to finish.")
        settings = runner_locations.host_settings(folder)
        parent = settings.get("sessions", folder / "Sessions.noindex")
        if "sessions" not in settings:
            runner_wire.prepare(parent)
        journal = folder / "pending-folders.json"
        with runner_locations.session(parent, settings, journal) as layout:
            locations = [layout.root] + [getattr(layout, key) for key in runner_locations.KEYS
                                         if key not in ("sessions", "results", "xcode") and getattr(layout, key) is not None]
            for path in locations:
                path.mkdir(mode=0o700, parents=True, exist_ok=True)
                with (path / ".testrelay-write").open("xb") as probe:
                    probe.write(b"test")
            count, _ = snapshot(items, layout.home)
        if any(path.exists() for path in locations):
            raise ValueError("Some temporary folders remain. Check the selected locations.")
        print(f"Verified {len(locations)} locations. Files cloned: {count}. Temporary data removed.")
