"""Explicit, one-way home snapshots for locally submitted tests only."""
import json
import os
from pathlib import Path
import stat
import subprocess as sp
import tarfile
import tempfile

if __package__:
    from . import prepare_image, runner_wire, vm_run, vm_setup
else:
    import prepare_image
    import runner_wire
    import vm_run
    import vm_setup


def sources(engine, *, home=None, base=None):
    if engine not in ("mac", "tart"):
        raise ValueError("Select a local environment.")
    home = (home or Path.home()).resolve()
    state = (base or runner_wire.BASE).resolve()
    try:
        entries = json.loads((state / f"mirror-{engine}.json").read_text())
    except FileNotFoundError:
        return []
    if not isinstance(entries, list) or not all(isinstance(s, str) for s in entries):
        raise ValueError("Invalid mirror list.")
    items = []
    for name in entries:
        path = home / name
        if (not name or Path(name).is_absolute() or path == home or ".." in Path(name).parts
                or path.resolve(strict=True) != path or not path.is_relative_to(home)
                or path.is_relative_to(state) or state.is_relative_to(path)):
            raise ValueError(f"Choose a file or folder inside your home without links: {name}")
        if any(path.is_relative_to(other) or other.is_relative_to(path) for other, _ in items):
            raise ValueError("Remove overlapping paths from the mirror list.")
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
            raise ValueError("A mirrored folder contains the temporary home. Choose a narrower folder.")
        target = destination / relative
        target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        visit(source, target)
    return count, size


def send(name, items):
    if not items:
        return 0, 0
    archive = "/private/tmp/testrelay-home.tar.gz"
    with tempfile.TemporaryDirectory() as folder, tempfile.TemporaryFile() as out:
        result = snapshot(items, Path(folder))
        with tarfile.open(fileobj=out, mode="w:gz", compresslevel=1) as tar:
            for _, relative in items:
                tar.add(Path(folder) / relative, arcname=str(relative))
        vm_run.transfer(name, out, archive)
        # No host mount. Only the disposable guest receives these files.
        sp.run([vm_run.probe.TART, "exec", name, "/bin/sh", "-ec",
                'test "$(/usr/sbin/sysctl -n kern.hv_vmm_present)" = 1; '
                'test -n "$HOME"; /usr/bin/tar -xzf "$1" -C "$HOME"; '
                '/bin/rm "$1"',
                "testrelay", archive], timeout=600, check=True)
        return result


def check(engine):
    items = sources(engine)
    if not items:
        raise ValueError("Add a file or folder first.")
    if engine == "mac":
        if __package__:
            from . import runner_locations
        else:
            import runner_locations
        settings = runner_locations.read(runner_wire.BASE)
        parent = settings.get("home") or settings.get("sessions")
        with tempfile.TemporaryDirectory(dir=parent) as folder:
            count, size = snapshot(items, Path(folder))
    else:
        vm_setup.configure_tart()
        image = vm_setup.default_image()
        vm_setup.inspect_image(image)
        with vm_run.probe.vm_slot(True), vm_run.desktop(image) as name:
            count, size = send(name, items)
    print(f"Copied {count} file{'s' if count != 1 else ''} ({size:,} bytes). Test copy removed.", flush=True)
