#!/usr/bin/python3 -IB
"""Run Xcode tests locally or on a paired Mac Build Tools host."""
import contextlib
import argparse
import fcntl
import getpass
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess as sp
import sys
import tarfile
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agents
import runner_choices as choices
import runner_jobs as jobs
import runner_locations as locations
import runner_mirror as mirror
import runner_options as settings
import runner_pictures as pictures
import runner_records as records
import runner_wire as wire
import vm_run


def peers():
    return wire.BASE / "Runners"


def alias_file(alias):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,39}", alias):
        raise ValueError("Choose a simple runner name such as mini.")
    return peers() / (alias + ".json")


def response(sock):
    reply = wire.receive(sock)
    if "error" in reply:
        if str(reply["error"]).startswith("Runner busy."):
            raise records.Busy(str(reply["error"])[:300])
        if reply.get("stopped") is True:
            raise InterruptedError(str(reply["error"])[:300])
        raise ValueError(str(reply["error"])[:300])
    return reply


def pair(alias, invite, address=None):
    file = alias_file(alias)
    wire.prepare(file.parent)
    if file.exists():
        raise ValueError("Name already paired. Choose another name or forget it first.")
    peer = wire.invited(invite)
    if address:
        peer["host"] = address
    with wire.connect(peer) as sock:
        wire.send(sock, action="pair", secret=peer.pop("secret"), name=socket.gethostname()[:80])
        reply = response(sock)
    with file.open("x") as out:
        json.dump(dict(peer, id=reply["id"], token=reply["token"]), out)
    print(f"Paired {alias} with {peer['host']}.")


def hosts(records):
    known = {}
    for file in sorted(peers().glob("*.json")):
        peer = wire.load(file)
        known[peer["pin"]] = (file.stem, peer)
    for record in records:
        alias = known.pop(record["pin"], ("unpaired",))[0]
        print(f"{alias}\t{record['host']}:{record['port']}\tnearby")
    for alias, peer in known.values():
        print(f"{alias}\t{peer['host']}:{peer['port']}\tsaved")
    if not records and not known:
        print("No runners found. On the other Mac, open Mac Build Tools and choose Settings, then Invite a Mac.")


def selected_server():
    """The Mac that `mbt test` uses when it names none, or None for this one."""
    values = choices.read()
    if values["on"] and values["tests"] and not choices.paired(values["host"]):
        raise ValueError(f"Tests are set to run on {values['host']}, which is not paired. Change it in Mac Build Tools, or add --local.")
    return choices.host("test", Path.cwd()) or choices.earlier(Path.cwd())


def selected_engine(base):
    try:
        value = (base / "local-engine").read_text().strip()
    except FileNotFoundError:
        return "mac"
    if value not in ("mac", "tart"):
        raise ValueError("Select This Mac or Tart VM in Mac Build Tools.")
    return value


def local_test(job, root, results, engine):
    # Local execution uses the same job contract without a listener or pairing.
    if engine not in ("mac", "tart"):
        raise ValueError("Choose mac or tart.")
    jobs.validate(job)
    folder = wire.BASE / "Local"
    wire.prepare(folder)
    with records.track(job, root, engine=engine, echo=True) as record, (folder / "run.lock").open("a") as lock, \
            tempfile.TemporaryFile() as source, tempfile.TemporaryFile() as output:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            record.phase("Waiting")
            fcntl.flock(lock, fcntl.LOCK_EX)
            record.phase("Copying")
        settings = locations.host_settings(folder)
        sessions = settings.get("sessions", folder / "Sessions.noindex")
        if "sessions" not in settings:
            wire.prepare(sessions)
        vm_run.pack_source(jobs.LimitedFile(source, jobs.MAX_PROJECT), root)
        code, log = jobs.run_job(job, source, output, sessions, lambda: False,
                                 overrides=settings if engine == "mac" else {},
                                 journal=folder / "pending-folders.json", tart=engine == "tart", local=True, record=record)
        sys.stdout.buffer.write(log)
        sys.stdout.buffer.flush()
        saved = save_results(output, results) if output.tell() else None
        record.finish(code, result=saved)
        return code


def save_results(archive, results):
    results.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix="run-", dir=results)).resolve()
    try:
        jobs.unpack(archive, directory, result=True)
    except BaseException:
        shutil.rmtree(directory)
        raise
    print(f"Result {directory / jobs.RESULT}", file=sys.stderr)
    return directory / jobs.RESULT


def upload(sock, source, listed, reply, host):
    """Send the project, or only what the other Mac's copy lacks. Returns the bytes sent."""
    size = source.seek(0, os.SEEK_END)
    if reply.get("mirror") is not True:
        print(f"Sending {size / 1048576:.1f} MiB to {host}.", file=sys.stderr, flush=True)
        sock.settimeout(60)
        wire.copy_out(sock, source)
        return size
    sock.settimeout(120)
    sock.sendall(listed)
    length = response(sock).get("missing")
    if type(length) is not int or not 0 < length <= mirror.MAX_INDEX:
        raise ValueError("Invalid response from the other Mac.")
    names = mirror.unpacked(wire.read(sock, length))
    if not isinstance(names, list) or not all(isinstance(name, str) for name in names):
        raise ValueError("Invalid response from the other Mac.")
    with tempfile.TemporaryFile() as changes:
        if len(names) == len(mirror.unpacked(listed)):
            # Nothing is there yet, and it is packed already.
            changes = source
        elif names:
            mirror.difference(source, set(names), changes)
        size = changes.seek(0, os.SEEK_END)
        print(f"Sending {len(names)} changed {'file' if len(names) == 1 else 'files'}, {size / 1048576:.1f} MiB, to {host}.",
              file=sys.stderr, flush=True)
        wire.send(sock, size=size)
        wire.copy_out(sock, changes)
    return size


def manage(peer, changes=None, clear=False):
    with wire.connect(peer) as sock:
        wire.send(sock, action="options", id=peer["id"], token=peer["token"],
                  **({"changes": changes} if changes else {}), **({"clear": True} if clear else {}))
        # Measuring a large cache and a first look at Xcode take a moment.
        sock.settimeout(60)
        try:
            return response(sock)
        except ValueError as error:
            if str(error) == "Invalid test request.":
                raise ValueError("The other Mac needs a newer Mac Build Tools for this.") from error
            raise


def remove(project):
    """Delete a project's results here, and its copies and builds on every paired Mac. Its own files stay."""
    mirror.valid_key(project)
    if any(records.going(item) for item in records.read(project)):
        raise ValueError("This project is running. Stop it first.")
    left = []
    for file in sorted(peers().glob("*.json")):
        try:
            peer = wire.load(file)
            with wire.connect(peer) as sock:
                wire.send(sock, action="remove", id=peer["id"], token=peer["token"], repository=project)
                sock.settimeout(60)
                response(sock)
        except ValueError as error:
            if "Stop it first" in str(error):
                raise
            left.append(file.stem)
        except OSError:
            left.append(file.stem)
    records.forget(project, results=Path.home() / "Library/Developer/MacBuildTools/Results")
    agents.forget(project)
    print("Removed." + (f" Its copy on {' and '.join(left)} could not be deleted now. It goes when the space is needed." if left else ""))


def update(peer, alias):
    """Have the other Mac install the newest version, and wait until it is back."""
    app = manage(peer).get("app", {})
    before, told = app.get("version", ""), ""
    if "updates" not in app:
        raise ValueError(f"Mac Build Tools {before} on {alias} can't be updated from here. Update it there once.")
    manage(peer, {"update": True})
    left = time.monotonic() + 3600
    while time.monotonic() < left:
        time.sleep(3)
        try:
            app = manage(peer).get("app", {})
        except OSError:
            app = {}
        if "updates" not in app:
            # It is restarting, or is back and has not said what it is yet.
            app = {"updates": "Restarting"}
        if app.get("version", before) not in ("", before):
            print(f"{alias} now has Mac Build Tools {app['version']}.")
            return 0
        state = app.get("updates", "on")
        if state == "on":
            print(f"{alias} has the newest version, {before}.")
            return 0
        if state.startswith("The update failed"):
            raise ValueError(state)
        if state != told:
            print(f"{state}…", file=sys.stderr, flush=True)
            told = state
    raise ValueError(f"{alias} has not finished updating.")


def send_copy(peer, root):
    """Bring the other Mac's copy of this repository up to date, without running anything."""
    with tempfile.TemporaryFile() as source:
        vm_run.pack_source(jobs.LimitedFile(source, jobs.MAX_PROJECT), root)
        size, listed = source.tell(), mirror.packed(mirror.index(source))
        with wire.connect(peer) as sock:
            wire.send(sock, action="mirror", id=peer["id"], token=peer["token"], size=size, index=len(listed),
                      repository=mirror.repository(root))
            reply = response(sock)
            if reply.get("mirror") is not True:
                raise ValueError("The other Mac did not accept a copy.")
            upload(sock, source, listed, reply, peer["host"])
            sock.settimeout(300)
            if response(sock).get("mirrored") is not True:
                raise ValueError("The other Mac did not keep the copy.")
    print(f"The copy on {peer['host']} is up to date.")


def show(report):
    """The same facts for a person at a terminal."""
    def size(value):
        return f"{value / (1 << 30):.1f} GB"
    if "machine" not in report:
        rows = []
    else:
        rows = facts(report, size)
    rows += [("option " + name, "on" if value is True else "off" if value is False else value)
             for name, value in report["options"].items()]
    rows += [("change", f"{time.strftime('%Y-%m-%d %H:%M', time.localtime(item['at']))}  {item['who']}: {item['what']}")
             for item in report.get("changes", [])]
    for name, value in rows:
        print(f"{name}\t{value}")


def facts(report, size):
    machine, running = report["machine"], report.get("active", [])
    rows = [("role", report.get("role", "")), ("environments", ", ".join(report.get("environments", []))),
            ("mac", f"{machine.get('chip')}, {machine.get('cores')} cores, macOS {machine.get('macOS')}, Xcode {machine.get('xcode') or 'missing'}"),
            ("memory", f"{size(machine.get('memoryFree', 0))} free of {size(machine.get('memory', 0))}"),
            ("disk", f"{size(machine.get('diskFree', 0))} free of {size(machine.get('disk', 0))}"),
            ("load", machine.get("load")), ("other build", machine.get("build") or "none"),
            ("tests", ", ".join(item["state"] + (" (yours)" if item.get("yours") else "") for item in running) or "none")]
    rows += [("image " + image["name"], "ready" if image["ready"] else "not ready") for image in report.get("images", [])]
    rows += [("app " + name, value) for name, value in report.get("app", {}).items()]
    storage = report.get("storage", {})
    rows.append(("kept", f"{size(storage.get('bytes', 0))} for {storage.get('projects', 0)} projects"))
    return rows


def server_for_app():
    """The Mac an app opens on when none is named: the one chosen in the app, or the only one there is."""
    if choices.paired(server := choices.read()["host"]):
        return server
    names = [file.stem for file in peers().glob("*.json")]
    if len(names) != 1:
        raise ValueError("Choose a Mac with --host." if names else "Add a Mac first, in Mac Build Tools.")
    return names[0]


def show_app(record):
    """Bring this run's page up in Mac Build Tools."""
    app = Path(__file__).resolve().parents[3]
    if app.suffix == ".app":
        sp.run(["/usr/bin/open", "-a", str(app), "mac-build-tools://run/" + record.data["id"]],
               stdin=sp.DEVNULL, capture_output=True, timeout=30)


@contextlib.contextmanager
def admitted(peer, request, patience=30):
    """A connection on which the other Mac took the request. A run being replaced may still be closing there."""
    deadline = time.monotonic() + patience
    while True:
        with wire.connect(peer) as sock:
            wire.send(sock, **request)
            try:
                reply = response(sock)
            except records.Busy:
                if time.monotonic() >= deadline:
                    raise
            else:
                yield sock, reply
                return
        time.sleep(0.3)


def submit(peer, job, root, results, engine=None, *, alias=None, opens=False, shows=False):
    jobs.validate(job)
    if not (root / job["project"]).is_dir():
        raise ValueError("Run from your Git root with a relative Xcode project path.")
    repository = choices.sent(root, job["project"])
    with records.track(job, root, engine=engine, host=alias or peer.get("host"), echo=True, opens=opens, repository=repository) as record, \
            tempfile.TemporaryFile() as source:
        vm_run.pack_source(jobs.LimitedFile(source, jobs.MAX_PROJECT), root)
        size, listed = source.tell(), mirror.packed(mirror.index(source))
        # A host before 0.3.3 ignores the index and takes the whole project.
        request = dict(index=len(listed), repository=repository, action="run" if opens else "test", id=peer["id"],
                       token=peer["token"], job=job, size=size, progress=True, run=record.data["id"], **({"engine": engine} if engine else {}))
        with admitted(peer, request) as (sock, reply):
            if reply.get("ready") is not True:
                raise ValueError("Runner rejected the project.")
            if shows:
                show_app(record)
            if engine and reply.get("engine") != engine:
                raise ValueError(f"Runner did not confirm {engine}. No project sent. Update Mac Build Tools there or check what is turned on.")
            if job["ios"] and reply.get("engine") not in ("mac", "tart"):
                # An old host that names none would run it as a macOS test.
                raise ValueError("Runner did not say where it runs iOS tests. No project sent. Update Mac Build Tools there.")
            if reply.get("engine") in ("mac", "tart"):
                record.data["engine"] = reply["engine"]
            record.data["sent"] = upload(sock, source, listed, reply, peer["host"])
            # The host returns its log at the end. A host before 0.3.2 says nothing until then.
            record.phase("Running")
            sock.settimeout(2500)
            waited = time.monotonic()
            # The other Mac closes an open app by itself after its own limit.
            deadline = time.monotonic() + (9 * 3600 if opens else 2700) + settings.WAIT_LIMIT
            with contextlib.nullcontext() if opens else pictures.follow(peer, record.frame, record.data["id"]):
                while "progress" in (done := response(sock)):
                    record.merge(done["progress"])
                    if record.data["phase"] == "Queued":
                        # Its turn has a limit of its own there.
                        deadline += time.monotonic() - waited
                    waited = time.monotonic()
                    if waited >= deadline:
                        raise TimeoutError("The other Mac took too long.")
                    # It speaks every 15 seconds. Checking and packing a large result can take minutes.
                    sock.settimeout(300)
            record.echo = False
            sock.settimeout(60)
            for key, limit in (("code", 255), ("log", jobs.MAX_LOG), ("result", jobs.MAX_RESULT)):
                if type(done.get(key)) is not int or not 0 <= done[key] <= limit:
                    raise ValueError("Invalid test response.")
            log = wire.read(sock, done["log"])
            sys.stdout.buffer.write(log)
            sys.stdout.buffer.flush()
            record.feed(log)
            saved = None
            if done["result"]:
                with tempfile.TemporaryFile() as archive:
                    wire.copy_in(sock, archive, done["result"])
                    saved = save_results(archive, results)
            elif done["code"] == 0 and done.get("large") is not True:
                raise ValueError("Missing Xcode test result.")
            record.finish(done["code"], result=saved)
            return done["code"]


def main(args):
    os.umask(0o077)
    if args[:1] == ["_guest"] and len(args) == 2:
        return jobs.guest_worker(json.loads(args[1]))
    if args == ["locations", "--check"]:
        import disposable
        disposable.check()
        return 0
    if args[:1] in (["_host"], ["_tart_host"]) and len(args) == 2:
        import runner_host
        runner_host.serve(args[1], tart=args[0] == "_tart_host")
        return 0
    if args[:1] == ["_hosts"] and len(args) == 2:
        hosts(json.loads(args[1]))
        return 0
    if args[:1] == ["_view"] and len(args) == 3:
        peer = wire.load(alias_file(args[1]))
        if not peer:
            raise ValueError("That Mac is no longer paired.")
        pictures.view(peer, args[2], sys.stdin.fileno(), sys.stdout.fileno())
        return 0
    if args == ["_agent-hook"]:
        return agents.hook(sys.stdin)
    parser = argparse.ArgumentParser(prog="mbt")
    commands = parser.add_subparsers(dest="action", required=True)
    folders = commands.add_parser("locations", help="View or change this Mac’s runner folders.")
    folders.add_argument("--reset", action="store_true", help="Restore all defaults before applying changes.")
    for key in locations.KEYS:
        folders.add_argument("--" + key, metavar="PATH", help="Existing path, default to reset, or removed to remove from the list.")
    match = commands.add_parser("pair", help="Paste a private invitation from the runner.")
    match.add_argument("alias")
    match.add_argument("--address", help="Override the Bonjour name with the host's IPv4 address.")
    commands.add_parser("forget").add_argument("alias")
    push = commands.add_parser("mirror", help="Keep a copy of this repository on a paired Mac, so tests send only changes.")
    push.add_argument("--host", dest="alias", required=True, help="Paired Mac name.")
    choose = commands.add_parser("options", help="View or change how a Mac runs tests from other Macs.")
    choose.add_argument("--host", dest="alias", help="Paired Mac name. Omit for this Mac.")
    choose.add_argument("--json", action="store_true")
    choose.add_argument("--clear", action="store_true", help="Delete the kept copies and compile caches there.")
    choose.add_argument("changes", nargs="*", metavar="NAME=VALUE", help="For example jobs=4 or cache=off.")
    commands.add_parser("update", help="Install the newest Mac Build Tools on a paired Mac, once its runs end.").add_argument(
        "--host", dest="alias", required=True, help="Paired Mac name.")
    helpers = commands.add_parser("agents", help="Send the full tests and Mac apps that Claude and Codex run to a paired Mac.")
    which = helpers.add_mutually_exclusive_group()
    which.add_argument("--host", dest="alias", help="Paired Mac name. Omit to see what is set.")
    which.add_argument("--off", action="store_true", help="Remove the hook and skill. Agents run everything here again.")
    helpers.add_argument("--show", action="store_true", help="Print what the switch adds to their settings. Changes nothing.")
    for kind, what in (("tests", "full and UI tests"), ("apps", "Mac apps")):
        helpers.add_argument("--" + kind, choices=("on", "off"), help=f"Whether {what} go there.")
    helpers.add_argument("--project", metavar="ID", help="Change this only for one project of those sent before.")
    which.add_argument("--remove", metavar="ID", help="Forget a project, and delete its results and its copies on paired Macs.")
    app = commands.add_parser("run", help="Build an app on a paired Mac, open it there and show it here.")
    app.add_argument("--host", dest="alias", help="Paired Mac name. Omit for the one chosen in the app.")
    app.add_argument("--project", required=True)
    app.add_argument("--scheme", required=True)
    app.add_argument("--ios", default="", metavar="MODEL", help="Open an iPhone or iPad app, on a simulator of this model made for it.")
    app.add_argument("--os", default="", metavar="VERSION")
    app.add_argument("--show", action="store_true", help="Bring the app’s live window up in Mac Build Tools.")
    test = commands.add_parser("test", aliases=["remote"], help="Run an Xcode test locally or on a paired Mac.")
    if args[:1] == ["remote"]:
        test.add_argument("alias")
    else:
        test.add_argument("--host", dest="alias", help="Paired Mac name. Omit for the one switched on in the app, or else this Mac.")
        test.add_argument("--local", action="store_true", help="Run on this Mac whatever is switched on in the app.")
    test.add_argument("--environment", dest="engine", choices=("mac", "tart"),
                      help="Where the test runs on that Mac: mac for its desktop, tart for a new VM.")
    # The name of --environment in 0.3.1.
    test.add_argument("--engine", choices=("mac", "tart"), help=argparse.SUPPRESS)
    test.add_argument("--project", required=True)
    test.add_argument("--scheme", required=True)
    test.add_argument("--plan", default="")
    test.add_argument("--ios", default="", metavar="MODEL", help="Test on a simulator of this model, made for the test and deleted after it.")
    test.add_argument("--os", default="", metavar="VERSION")
    test.add_argument("--results", type=Path)
    options = parser.parse_args(args)
    if options.action == "options" and options.alias is None:
        if options.clear:
            raise ValueError("Clear this Mac’s storage in Mac Build Tools, under Settings.")
        report = {"options": settings.change(settings.parse(options.changes)) if options.changes else settings.read()}
        print(json.dumps(report)) if options.json else show(report)
        return 0
    if options.action == "agents":
        if options.alias and not alias_file(options.alias).exists():
            raise ValueError("Unknown Mac. Use mbt hosts, then mbt pair NAME.")
        kinds = {kind: value == "on" for kind in ("tests", "apps") if (value := getattr(options, kind))}
        if options.project and (options.alias or options.off or options.remove or not kinds):
            raise ValueError("Add only --tests or --apps to --project.")
        if options.show:
            print(agents.shown(options.alias or choices.read()["host"] or "NAME"))
        elif options.remove:
            remove(options.remove)
        elif kinds and not (options.alias or options.off):
            agents.allow(project=options.project, **kinds)
        elif options.alias or options.off:
            done = " and ".join(agents.choose(options.alias, **kinds))
            print(f"{done} will use {options.alias}. Sessions already open may need a restart, and Codex asks you to trust the hook."
                  if options.alias else "Agents run everything on this Mac.")
        else:
            print(f"Agents use {choices.host()}." if choices.host() else "Agents run everything on this Mac.")
        return 0
    if options.action == "locations":
        locations.configure(wire.BASE, options)
        return 0
    if options.action in ("test", "remote"):
        job = {key: getattr(options, key) for key in ("project", "scheme", "plan", "ios", "os")}
        results = locations.result_parent(wire.BASE, options.results)
        if getattr(options, "local", False):
            if options.alias:
                raise ValueError("Choose --host or --local.")
        elif options.alias is None and (server := selected_server()):
            options.alias = server
            print(f"Running on {server}. Add --local to run on this Mac.", file=sys.stderr, flush=True)
        if options.alias is None:
            return local_test(job, Path.cwd(), results, options.engine or selected_engine(wire.BASE))
    if options.action == "run" and options.alias is None:
        options.alias = server_for_app()
    file = alias_file(options.alias)
    if options.action == "pair":
        invite = (getpass.getpass("Paste the runner invitation (hidden): ") if sys.stdin.isatty()
                  else sys.stdin.readline(2049)).strip()
        pair(options.alias, invite, options.address)
        with choices.change() as values:
            if not choices.paired(values["host"]):
                values.update(on=False, host=options.alias)
    elif options.action == "forget":
        if choices.read()["host"] == options.alias:
            try:
                agents.choose(None)
            except ValueError as error:
                # The hook does nothing without a paired Mac.
                print(f"The agents' hook is still installed. {error}", file=sys.stderr)
            with choices.change() as values:
                values.update(on=False, host=None)
        file.unlink()
        print("Forgot the local pairing. Revoke the client on the runner to remove access.")
    else:
        if not file.exists():
            raise ValueError("Unknown runner. Use mbt hosts, then mbt pair NAME.")
        peer = wire.load(file)
        if options.action == "mirror":
            send_copy(peer, Path.cwd())
            return 0
        if options.action == "update":
            return update(peer, options.alias)
        if options.action == "options":
            report = manage(peer, settings.parse(options.changes), options.clear)
            print(json.dumps(report)) if options.json else show(report)
            return 0
        if options.action == "run":
            job = dict(project=options.project, scheme=options.scheme, plan="", ios=options.ios, os=options.os)
            try:
                return submit(peer, job, Path.cwd(), None, "mac", alias=options.alias, opens=True, shows=options.show)
            except ValueError as error:
                if str(error) == "Invalid test request.":
                    raise ValueError(f"Update Mac Build Tools on {options.alias} to open apps there.") from error
                raise
        return submit(peer, job, Path.cwd(), results, options.engine, alias=options.alias)
    return 0


if __name__ == "__main__":
    if sys.argv[1:2] in (["test"], ["remote"], ["run"]):
        # Stop from the app unwinds the temporary folders, also under a shell that ignores interrupts.
        for sig in (signal.SIGINT, signal.SIGTERM):
            signal.signal(sig, signal.default_int_handler)
    try:
        sys.exit(main(sys.argv[1:]))
    except (KeyboardInterrupt, InterruptedError):
        sys.exit(130)
    except (OSError, KeyError, RuntimeError, ValueError, EOFError, sp.SubprocessError, tarfile.TarError) as error:
        print(f"Mac Build Tools runner failed. {error}", file=sys.stderr)
        sys.exit(1)
