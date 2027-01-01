"""Private records of submitted tests, for the app's run list. Never part of the test contract.

A record that cannot be written is dropped. It must not change a test's outcome.
"""
import contextlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import time
import uuid

import runner_wire as wire

KEEP = 50
# Tells the app whether a process number still belongs to the process that wrote a record.
LAUNCHED = time.time()
MAX_TESTS = 3000
XCTEST = re.compile(r"Test Case '-\[(\S+) (\S+)\]' (started|passed|failed|skipped)(?: \((\d+\.\d+) seconds\))?")
PARALLEL = re.compile(r"Test case '(.+?)' (passed|failed|skipped) on '.*' \((\d+\.\d+) seconds\)")
# Swift Testing prefixes each event with a symbol. "Test run" and "Test case" are not single tests.
SWIFT = re.compile(r"^[^\x00-\x7f]\s+Test (?!run |case )(.+?)(?: with \d+ test cases?)? (started|passed|failed|skipped)\b(?: after (\d+\.\d+) seconds)?")
XCTEST_ISSUE = re.compile(r"(?:([^/:]+\.\w+):(\d+): )?error: -\[(\S+) (\S+)\] : (.+)")
SWIFT_ISSUE = re.compile(r"^[^\x00-\x7f]\s+Test (.+?) recorded an issue(?: with \d+ arguments? .+?)? at (.+?): (.+)")
# Known issues and warnings do not fail a test, and their text can hold words such as "failed".
SWIFT_NOTE = re.compile(r"^[^\x00-\x7f]\s+Test .+? recorded an? (?:known issue|issue|warning)\b")

# What a build is doing, from Xcode's own steps and the tools its scripts run.
STEP = re.compile(r"^(\w+) (.+) \(in target '(.+?)' from project '.+?'\)$")
STEPS = dict(SwiftCompile="Compiling", CompileC="Compiling", SwiftEmitModule="Compiling", Ld="Linking", CodeSign="Signing",
             CompileAssetCatalogVariant="Compiling assets for", PhaseScriptExecution="Running script")
PLAIN = re.compile(r"^(?:Compiling|Building|Downloading|Downloaded|Fetching|Cloning|Checking out|Resolve Package Graph|\[bootstrap\]) ?.*")
STATES = ("running", "passed", "failed", "skipped")


def activity(text):
    """A short line for a build step, or None for the rest of the log."""
    if match := STEP.match(text):
        verb = STEPS.get(match[1])
        if match[1] == "PhaseScriptExecution":
            name = re.split(r"(?<!\\) ", match[2])[0].replace("\\", "")
            return clean(f"{verb} {name}")
        return verb and clean(f"{verb} {match[3]}")
    text = text.strip()
    return clean(text) if PLAIN.match(text) else None


def shorter(text, limit=300):
    """The file and line at the end stay."""
    if len(text) <= limit:
        return text
    place = match[0] if (match := re.search(r" \([^()]+:\d+\)$", text)) and len(match[0]) < 100 else ""
    return text[:limit - len(place)] + place


def clean(text, limit=160):
    return "".join(c for c in text if c.isprintable())[:limit]


def directory():
    return wire.BASE / "Runs"


class Busy(ValueError):
    """The other Mac still has a run from this one."""


class Record:
    def __init__(self, job, root, *, engine, host=None, client=None, echo=False, opens=False, repository=None):
        self.partial = b""
        # What an app this run opened is shown from, while it is open.
        self.shows = None
        self.echo, self.said, self.told = echo, None, 0
        self.changed = {}
        self.tests, self.issues = {}, {}
        self.saved = 0
        key = str(uuid.uuid4()).upper()
        self.file = directory() / (key + ".json")
        self.data = dict(id=key, pid=os.getpid(), project=Path(job["project"]).stem, scheme=job["scheme"],
                         path=job["project"] if client else str(root / job["project"]),
                         branch="" if client else branch(root), engine=engine, host=host,
                         device=job["ios"], plan=job.get("plan", ""), os=job.get("os", ""), root="" if client else str(root),
                         repository=repository, phase="Copying", started=time.time(), launched=LAUNCHED,
                         sender=client and dict(id=client[0], name=client[1]), **({"kind": "app"} if opens else {}))
        self.save(force=True)
        prune()

    @property
    def frame(self):
        return self.file.with_suffix(".jpg")

    def save(self, force=False):
        steps = self.data.setdefault("steps", [])
        if self.data["phase"] != (steps[-1]["name"] if steps else None) and len(steps) < 20:
            steps.append(dict(name=self.data["phase"], at=time.time()))
        if not force and time.monotonic() - self.saved < 0.5:
            return
        self.saved = time.monotonic()
        tests = [dict(name=name, **item, **({"message": self.issues[name]} if name in self.issues else {}))
                 for name, item in self.tests.items()]
        with contextlib.suppress(OSError):
            wire.prepare(self.file.parent)
            wire.save(self.file, dict(self.data, tests=tests))

    def phase(self, name):
        self.enter(name)
        self.save(force=True)
        self.say()

    def enter(self, name):
        self.data["phase"] = name
        if name == "Open":
            # A failure after this is the app's own, not the build's.
            self.data.update(opened=True, now="")

    def say(self):
        """Tell the terminal that started this test how it is going."""
        if not self.echo:
            return
        phase, clock = self.data["phase"], int(time.time() - self.data["started"])
        stamp = f"[{clock // 60}:{clock % 60:02}]"
        counts = {state: sum(item["state"] == state for item in self.tests.values()) for state in STATES}
        if phase == "Testing":
            text = f"Testing: {counts['passed']} passed, {counts['failed']} failed"
            if running := [name for name, item in self.tests.items() if item["state"] == "running"]:
                text += ". Now: " + clean(running[-1])
        else:
            text = phase + (": " + self.data["now"] if self.data.get("now") else "")
        previous, since = self.said, time.monotonic() - self.told
        # A new step shows at once. Within one, a line every ten seconds is enough.
        if previous is None or previous[0] != phase or since >= 30 or (since >= 10 and previous[1] != text):
            self.said, self.told = (phase, text), time.monotonic()
            with contextlib.suppress(OSError, ValueError):
                print(stamp, text, file=sys.stderr, flush=True)

    def progress(self):
        """What the sending Mac has not been told yet, small enough for one message."""
        fresh, size = [], 0
        while self.changed:
            name = next(iter(self.changed))
            item = dict(self.tests[name], name=name)
            if len(name) <= 300:
                if name in self.issues:
                    item["message"] = shorter(self.issues[name])
                size += len(json.dumps(item))
                if size > 10000:
                    break
                fresh.append(item)
            del self.changed[name]
        return dict(phase=self.data["phase"], now=self.data.get("now", ""), tests=fresh)

    def merge(self, update):
        """Progress from the Mac running this test. It is shown, and never decides the outcome."""
        phase, now, tests = (update.get(key) for key in ("phase", "now", "tests")) if isinstance(update, dict) else (None,) * 3
        if not isinstance(phase, str) or not isinstance(now, str) or not isinstance(tests, list):
            raise ValueError("Invalid test progress.")
        self.data["now"] = clean(now)
        self.enter(clean(phase, 40))
        for item in tests:
            if not isinstance(item, dict) or not isinstance(item.get("name"), str) or item.get("state") not in STATES:
                raise ValueError("Invalid test progress.")
            name = clean(item["name"], 300)
            if name not in self.tests and len(self.tests) >= MAX_TESTS:
                continue
            seconds = item.get("seconds")
            self.tests[name] = dict(state=item["state"], **({"seconds": seconds} if type(seconds) is float else {}))
            if isinstance(item.get("message"), str):
                self.issues.setdefault(name, clean(item["message"], 600))
        self.save(force=True)
        self.say()

    def feed(self, data):
        """Consume a piece of the Xcode log as it is written, or none, to say the run is still going."""
        if not data:
            return self.say()
        lines = (self.partial + data).split(b"\n")
        self.partial = lines.pop()[-16384:]
        before = self.data["phase"]
        for raw in lines:
            self.line(raw.decode(errors="replace"))
        if self.data["phase"] == "Starting VM":
            self.data["phase"] = "Building"
        self.save(force=self.data["phase"] != before)
        self.say()

    def line(self, text):
        seconds = None
        if match := XCTEST.search(text):
            name, state, seconds = match[1].split(".")[-1] + "/" + match[2], match[3], match[4]
        elif match := PARALLEL.search(text):
            name, state, seconds = match[1], match[2], match[3]
        elif match := SWIFT_ISSUE.match(text):
            self.issues.setdefault(match[1].strip('"'), f"{match[3][:500]} ({match[2]})")
            return
        elif SWIFT_NOTE.match(text):
            return
        elif match := SWIFT.match(text):
            name, state, seconds = match[1].strip('"'), match[2], match[3]
        elif match := XCTEST_ISSUE.search(text):
            place = f" ({match[1]}:{match[2]})" if match[1] else ""
            self.issues.setdefault(match[3].split(".")[-1] + "/" + match[4], match[5][:500] + place)
            return
        else:
            if self.data["phase"] != "Testing" and (now := activity(text)):
                self.data["now"] = now
            return
        self.data["phase"] = "Testing"
        if name not in self.tests and len(self.tests) >= MAX_TESTS:
            return
        self.tests[name] = dict(state="running" if state == "started" else state,
                                **({"seconds": float(seconds)} if seconds else {}))
        self.changed[name] = True

    def finish(self, code, *, result=None, problem=None, stopped=False):
        self.echo = False
        if self.partial:
            self.feed(b"\n")
        for name, item in list(self.tests.items()):
            if item["state"] == "running":
                # A crash or a stop leaves a started test without a result. In a run that passed, only its line was missed.
                self.tests[name] = dict(state="skipped" if stopped else "failed" if code else "passed")
        self.data.update(phase="Finished", ended=time.time(), code=code, stopped=stopped,
                         result=str(result) if result else None, problem=problem)
        self.save(force=True)
        for path in (self.frame, self.frame.with_suffix(".watch"), self.frame.with_suffix(".input")):
            with contextlib.suppress(OSError):
                path.unlink()


def branch(root):
    with contextlib.suppress(OSError, sp.SubprocessError):
        name = sp.check_output(["/usr/bin/git", "symbolic-ref", "--short", "-q", "HEAD"], cwd=root,
                               text=True, timeout=5, stderr=sp.DEVNULL).strip()
        if name:
            return name[:200]
    return Path(root).name


def discard(path):
    for item in (path, *(path.with_suffix(end) for end in (".jpg", ".watch", ".input"))):
        with contextlib.suppress(OSError):
            item.unlink()


def one(path):
    with contextlib.suppress(OSError, ValueError):
        data = json.loads(path.read_text())
        return data if isinstance(data, dict) else {}
    return {}


def prune():
    """The newest are kept, and the last one of each project, which its page shows."""
    with contextlib.suppress(OSError):
        files = sorted(directory().glob("*.json"), key=lambda path: path.stat().st_mtime, reverse=True)
        if len(files) <= KEEP:
            return
        shown = {one(path).get("repository") for path in files[:KEEP]} | {None}
        for path in files[KEEP:]:
            if (project := one(path).get("repository")) in shown:
                discard(path)
            shown.add(project)


def going(data):
    """Whether the process that wrote this record is still there."""
    if data.get("ended") or not isinstance(data.get("pid"), int) or data["pid"] < 2:
        return False
    with contextlib.suppress(OSError, ValueError, sp.SubprocessError):
        text = sp.run(["/bin/ps", "-o", "lstart=", "-p", str(data["pid"])], capture_output=True, text=True, timeout=5, env={"LC_ALL": "C"}).stdout
        return abs(time.mktime(time.strptime(text.strip())) - data.get("launched", data["started"])) < 60
    return False


def read(repository, sender=None):
    """A project's records: this Mac's own, or those a paired Mac sent."""
    return [data for path in directory().glob("*.json") if (data := one(path)).get("repository") == repository
            and (data.get("sender") or {}).get("id") == sender]


def forget(repository, sender=None, results=None):
    """results is the app's own folder. A result put elsewhere is the person's."""
    for data in read(repository, sender):
        if results and data.get("result"):
            folder = Path(data["result"]).parent
            if folder.parent.resolve() == results.resolve() and folder.name.startswith("run-"):
                shutil.rmtree(folder, ignore_errors=True)
        discard(directory() / (Path(str(data.get("id"))).name + ".json"))


@contextlib.contextmanager
def track(job, root, *, engine, host=None, client=None, echo=False, opens=False, repository=None):
    """client is the (id, name) of a paired Mac that sent this test here."""
    record = Record(job, root, engine=engine, host=host, client=client, echo=echo, opens=opens, repository=repository)
    try:
        yield record
    except (KeyboardInterrupt, InterruptedError):
        record.finish(130, stopped=True)
        raise
    except BaseException as error:
        record.finish(1, problem=str(error)[:300])
        raise
    if "ended" not in record.data:
        record.finish(1)


def mirror(name, frame, stop):
    """Copy the guest's screen to one private file, only while the app is showing it."""
    import guest_ui
    ready, watch = False, frame.with_suffix(".watch")
    while not stop.wait(1.5):
        try:
            if time.time() - watch.stat().st_mtime > 8:
                continue
            if not ready:
                guest_ui.prepare(name)
                ready = True
            data, failed = guest_ui.perform(name, "desktop_screenshot", {})
            if not failed:
                part = frame.with_suffix(".part")
                part.write_bytes(data)
                os.replace(part, frame)
        except (OSError, sp.SubprocessError):
            # The guest folder appears after the transfer. Try again on the next turn.
            continue
