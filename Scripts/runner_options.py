"""What this Mac allows its test runs, and what it tells a paired Mac about itself."""
import contextlib
import functools
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess as sp
import time

import runner_wire as wire

# name: (default, lowest, highest) for a number, or a plain default for a switch.
OPTIONS = {"jobs": (2, 1, 32), "mirror": True, "cache": True, "storageGB": (20, 1, 500), "wait": True}
# What each role may do here. The host checks it on every request, and only its own user can give one.
ROLES = {"viewer": {"view"}, "tester": {"view", "test"}, "admin": {"view", "test", "manage"}}
DEFAULT_ROLE = "tester"
WAIT_LIMIT = 1200
# A build under way: Xcode's command line, and the job process of common CI runners.
BUILDS = ("xcodebuild", "Runner.Worker", "gitlab-runner-helper", "buildkite-agent-job")


def file():
    return wire.BASE / "options.json"


def check(name, value):
    rule = OPTIONS.get(name)
    if rule is None:
        raise ValueError(f"Unknown option {str(name)[:40]}.")
    if isinstance(rule, bool):
        if type(value) is not bool:
            raise ValueError(f"Choose on or off for {name}.")
    elif type(value) is not int or not rule[1] <= value <= rule[2]:
        raise ValueError(f"Choose {rule[1]} to {rule[2]} for {name}.")
    return value


def read():
    values = {name: rule if isinstance(rule, bool) else rule[0] for name, rule in OPTIONS.items()}
    try:
        saved = wire.load(file())
    except (OSError, ValueError):
        return values
    for name, value in (saved.items() if isinstance(saved, dict) else ()):
        # One bad value keeps its default and does not stop sharing.
        with contextlib.suppress(ValueError):
            values[name] = check(name, value)
    return values


def change(changes):
    if not isinstance(changes, dict):
        raise ValueError("Invalid settings.")
    values = dict(read(), **{name: check(name, value) for name, value in changes.items()})
    wire.prepare(file().parent)
    wire.save(file(), values)
    return values


def parse(pairs):
    changes = {}
    for pair in pairs:
        name, _, text = pair.partition("=")
        value = {"on": True, "off": False}.get(text.lower(), text)
        if isinstance(value, str) and re.fullmatch(r"\d{1,6}", value):
            value = int(value)
        changes[name] = value
    return changes


def role(client):
    """Macs paired before roles existed could run tests, and still can. An unknown role may only look."""
    name = client.get("role", DEFAULT_ROLE)
    return name if name in ROLES else "viewer"


def log(folder, who, what):
    """Who changed what on this Mac, newest last."""
    path = folder / "changes.jsonl"
    with contextlib.suppress(OSError):
        lines = path.read_text().splitlines()[-199:] if path.exists() else []
        lines.append(json.dumps(dict(at=time.time(), who=who, what=what[:200])))
        part = path.with_suffix(".part")
        part.write_text("\n".join(lines) + "\n")
        os.replace(part, path)


def changes(folder, limit=10):
    found = []
    with contextlib.suppress(OSError, ValueError):
        found = [json.loads(line) for line in (folder / "changes.jsonl").read_text().splitlines()[-limit:]]
    return found[::-1]


def tool(*args):
    with contextlib.suppress(OSError, sp.SubprocessError):
        return sp.run(args, capture_output=True, text=True, timeout=8, env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}).stdout.strip()
    return ""


def other_build():
    """The name of a build running on this Mac. Ask only while no test of ours is running."""
    names = {line.rsplit("/", 1)[-1] for line in tool("/bin/ps", "-axo", "comm=").splitlines()}
    return next((name for name in BUILDS if name in names), None)


@functools.lru_cache(maxsize=1)
def xcode_version(_when):
    """Slow to ask, and rarely different."""
    lines = tool("/usr/bin/xcodebuild", "-version").splitlines()
    return lines[0].replace("Xcode ", "") if lines else ""


def machine():
    chip, model, cores, memory = (tool("/usr/sbin/sysctl", "-n", key) for key in
                                  ("machdep.cpu.brand_string", "hw.model", "hw.ncpu", "hw.memsize"))
    pages = {name: int(count) for name, count in re.findall(r"^Pages (.+?): +(\d+)\.", tool("/usr/bin/vm_stat"), re.M)}
    size = re.search(r"page size of (\d+)", tool("/usr/bin/vm_stat"))
    spare = sum(pages.get(name, 0) for name in ("free", "inactive", "speculative", "purgeable")) * int(size[1] if size else 16384)
    boot = re.search(r"sec = (\d+)", tool("/usr/sbin/sysctl", "-n", "kern.boottime"))
    disk = shutil.disk_usage(Path.home())
    xcode = xcode_version(int(time.time()) // 600)
    return dict(chip=chip, model=model, cores=int(cores or 0), memory=int(memory or 0), memoryFree=spare,
                macOS=platform.mac_ver()[0], xcode=xcode,
                diskFree=disk.free, disk=disk.total, load=round(os.getloadavg()[0], 2),
                started=int(boot[1]) if boot else 0, build=other_build() or "")


def images():
    import vm_setup
    found = []
    with contextlib.suppress(OSError, ValueError, RuntimeError, sp.SubprocessError):
        default = vm_setup.default_image()
        chosen = vm_setup.selected_image()
        for name, folder in (("macOS", chosen), ("iOS", default.with_name("iOS.nosync"))):
            state = vm_setup.status(folder)
            found.append(dict(name=name, bytes=state["templateBytes"],
                              ready=bool(state["supported"] and state["tart"] and state["templateBytes"] and not state["issue"])))
    return found


def recent(client, limit=8):
    """The asking Mac's own tests. It is told nothing about another's."""
    import runner_records as records
    runs = []
    for path in records.directory().glob("*.json"):
        with contextlib.suppress(OSError, ValueError, KeyError, TypeError, AttributeError):
            data = json.loads(path.read_text())
            if (data.get("sender") or {}).get("id") != client:
                continue
            states = [item["state"] for item in data.get("tests", [])]
            runs.append(dict(scheme=data["scheme"][:100], engine=data["engine"], started=data["started"], ended=data.get("ended"),
                             code=data.get("code"), stopped=bool(data.get("stopped")), phase=data["phase"],
                             passed=states.count("passed"), failed=states.count("failed")))
    return sorted(runs, key=lambda run: run["started"], reverse=True)[:limit]


def wait_for_builds(cancelled, record=None, limit=WAIT_LIMIT):
    if not (name := other_build()):
        return
    deadline = time.monotonic() + limit
    while name:
        if record:
            record.data["now"] = f"{name} is running on this Mac"
            record.phase("Waiting for another build")
        until = time.monotonic() + 5
        while time.monotonic() < until:
            if cancelled():
                raise InterruptedError("Run cancelled.")
            time.sleep(0.2)
        name = other_build()
        if name and time.monotonic() >= deadline:
            raise ValueError("The other Mac is still busy with another build. Try again later.")
    if record:
        record.data["now"] = ""
