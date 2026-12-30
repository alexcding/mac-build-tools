#!/usr/bin/python3 -IB
"""Run Xcode tests locally or on a paired TestRelay host."""
import argparse
import fcntl
import getpass
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess as sp
import sys
import tarfile
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import runner_jobs as jobs
import runner_locations as locations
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
        print("No runners found. Start sharing in Mac Build Tools → Test Runner → Remote Access.")


def selected_engine(base):
    try:
        value = (base / "local-engine").read_text().strip()
    except FileNotFoundError:
        return "mac"
    if value not in ("mac", "tart"):
        raise ValueError("Select Local Mac or Tart VM in Mac Build Tools.")
    return value


def local_test(job, root, results, engine):
    # Local execution uses the same job contract without a listener or pairing.
    if engine not in ("mac", "tart"):
        raise ValueError("Choose mac or tart.")
    jobs.validate_engine(job, engine)
    folder = wire.BASE / "Local"
    wire.prepare(folder)
    with (folder / "run.lock").open("a") as lock, tempfile.TemporaryFile() as source, \
            tempfile.TemporaryFile() as output:
        fcntl.flock(lock, fcntl.LOCK_EX)
        settings = locations.host_settings(folder)
        sessions = settings.get("sessions", folder / "Sessions.noindex")
        if "sessions" not in settings:
            wire.prepare(sessions)
        vm_run.pack_source(jobs.LimitedFile(source, jobs.MAX_PROJECT), root)
        code, log = jobs.run_job(job, source, output, sessions, lambda: False,
                                 overrides=settings if engine == "mac" else {},
                                 journal=folder / "pending-folders.json", tart=engine == "tart", local=True)
        sys.stdout.buffer.write(log)
        sys.stdout.buffer.flush()
        if output.tell():
            save_results(output, results)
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


def submit(peer, job, root, results, engine=None):
    jobs.validate_engine(job, engine)
    if job["ios"]:
        # Older hosts may not advertise an engine. Never upload an iOS project to one.
        engine = "tart"
    if not (root / job["project"]).is_dir():
        raise ValueError("Run from your Git root with a relative Xcode project path.")
    with tempfile.TemporaryFile() as source:
        vm_run.pack_source(jobs.LimitedFile(source, jobs.MAX_PROJECT), root)
        size = source.tell()
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=job, size=size)
            reply = response(sock)
            if reply.get("ready") is not True:
                raise ValueError("Runner rejected the project.")
            if engine and reply.get("engine") != engine:
                raise ValueError(f"Runner did not confirm {engine}. No project sent. Check the host environment.")
            print(f"Sending {size / 1048576:.1f} MiB to {peer['host']}. Waiting for Xcode…",
                  file=sys.stderr, flush=True)
            sock.settimeout(60)
            wire.copy_out(sock, source)
            sock.settimeout(2500)
            done = response(sock)
            sock.settimeout(60)
            for key, limit in (("code", 255), ("log", jobs.MAX_LOG), ("result", jobs.MAX_RESULT)):
                if type(done.get(key)) is not int or not 0 <= done[key] <= limit:
                    raise ValueError("Invalid test response.")
            log = wire.read(sock, done["log"])
            sys.stdout.buffer.write(log)
            sys.stdout.buffer.flush()
            if done["result"]:
                with tempfile.TemporaryFile() as archive:
                    wire.copy_in(sock, archive, done["result"])
                    save_results(archive, results)
            elif done["code"] == 0:
                raise ValueError("Missing Xcode test result.")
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
    test = commands.add_parser("test", aliases=["remote"], help="Run an Xcode test locally or on a paired Mac.")
    if args[:1] == ["remote"]:
        test.add_argument("alias")
    else:
        test.add_argument("--host", dest="alias", help="Paired Mac name. Omit to run locally.")
    test.add_argument("--engine", choices=("mac", "tart"),
                      help="Override the app selection locally, or require this engine on the paired host.")
    test.add_argument("--project", required=True)
    test.add_argument("--scheme", required=True)
    test.add_argument("--plan", default="")
    test.add_argument("--ios", default="", metavar="MODEL", help="Requires a disposable Tart VM with an iOS template.")
    test.add_argument("--os", default="", metavar="VERSION")
    test.add_argument("--results", type=Path)
    options = parser.parse_args(args)
    if options.action == "locations":
        locations.configure(wire.BASE, options)
        return 0
    if options.action in ("test", "remote"):
        job = {key: getattr(options, key) for key in ("project", "scheme", "plan", "ios", "os")}
        results = locations.result_parent(wire.BASE, options.results)
        if options.alias is None:
            return local_test(job, Path.cwd(), results, options.engine or selected_engine(wire.BASE))
    file = alias_file(options.alias)
    if options.action == "pair":
        invite = (getpass.getpass("Paste the runner invitation (hidden): ") if sys.stdin.isatty()
                  else sys.stdin.readline(2049)).strip()
        pair(options.alias, invite, options.address)
    elif options.action == "forget":
        file.unlink()
        print("Forgot the local pairing. Revoke the client on the runner to remove access.")
    else:
        if not file.exists():
            raise ValueError("Unknown runner. Use mbt hosts, then mbt pair NAME.")
        return submit(wire.load(file), job, Path.cwd(), results, options.engine)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, KeyError, RuntimeError, ValueError, EOFError, sp.SubprocessError, tarfile.TarError) as error:
        print(f"Mac Build Tools runner failed. {error}", file=sys.stderr)
        sys.exit(1)
