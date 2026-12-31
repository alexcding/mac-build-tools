"""What this Mac sends away: the Mac it uses, which work goes there, and the projects sent so far."""
import contextlib
import fcntl
import re
import subprocess as sp
from pathlib import Path
import time

import runner_mirror as mirror
import runner_wire as wire

KINDS = {"test": "tests", "run": "apps"}


def file():
    return wire.BASE / "agents.json"


def paired(name):
    return isinstance(name, str) and bool(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,39}", name)) and (wire.BASE / "Runners" / (name + ".json")).exists()


def read():
    found = {}
    with contextlib.suppress(OSError, ValueError):
        found = wire.load(file())
    if not found:
        # Before 0.3.7 the choice was one name.
        with contextlib.suppress(OSError):
            if name := (wire.BASE / "agents-host").read_text().strip():
                found = dict(on=True, host=name)
    found = found if isinstance(found, dict) else {}
    projects = found.get("projects")
    return dict(on=found.get("on") is True, host=found.get("host"), tests=found.get("tests") is not False, apps=found.get("apps") is not False,
                projects={key: item for key, item in projects.items() if isinstance(item, dict)} if isinstance(projects, dict) else {})


@contextlib.contextmanager
def change():
    """The choices, saved when the caller is done with them. The app and several runs may change them at once."""
    wire.prepare(wire.BASE)
    with (wire.BASE / "agents.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        values = read()
        yield values
        wire.save(file(), values)
        (wire.BASE / "agents-host").unlink(missing_ok=True)


def host(action=None, folder=None):
    """The Mac this work goes to, or None where it runs as without this app."""
    values = read()
    if not values["on"] or not paired(values["host"]):
        return None
    if action:
        kind = KINDS[action]
        if not values[kind] or (folder and values["projects"].get(mirror.repository(folder), {}).get(kind) is False):
            return None
    return values["host"]


def earlier(folder):
    """The Mac chosen before 0.3.7 for a person's own `mbt test`. It stands until the switch is used."""
    values, name = read(), None
    with contextlib.suppress(OSError):
        name = (wire.BASE / "default-server").read_text().strip()
    kept = values["projects"].get(mirror.repository(folder), {}).get("tests") is False if name else False
    return name if not values["on"] and not kept and paired(name) else None


def main_checkout(root):
    """The folder every worktree of this repository came from."""
    with contextlib.suppress(OSError, sp.SubprocessError):
        shared = Path(sp.check_output(["/usr/bin/git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=root, text=True,
                                      timeout=5, stderr=sp.DEVNULL).strip())
        if shared.name == ".git":
            return shared.parent
    return Path(root)


def sent(root, project):
    """Lists a project the first time work of it is sent. Its worktrees are one project."""
    key = mirror.repository(root)
    with change() as values:
        item = values["projects"].setdefault(key, dict(name=Path(project).stem[:100], path=str(main_checkout(root)), tests=True, apps=True))
        item["used"] = time.time()
    return key
