"""Private control pipe from Mac Build Tools.app and a bounded, paired test host."""
import contextlib
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import secrets
import select
import socket
import ssl
import subprocess as sp
import sys
import tarfile
import tempfile
import threading
import time
from functools import partial

import runner_jobs as jobs
import runner_locations as locations
import runner_mirror as mirror
import runner_options as options
import runner_pictures as pictures
import runner_records as records
import runner_wire as wire


# An app someone forgot does not hold this Mac for ever.
OPEN_LIMIT = 8 * 3600
OPEN = "Running an app"


class Progress:
    """Tells a sender that asked how its test is going. Older senders expect one reply at the end."""
    def __init__(self, sock, wanted):
        self.sock, self.wanted = sock, wanted
        self.record, self.sent, self.last = None, None, 0

    def tick(self):
        now = time.monotonic()
        if not self.wanted or now - self.last < 1:
            return
        update = self.record.progress() if self.record else dict(phase="Queued", now="", tests=[])
        # An unchanged one now and then tells the sender this Mac is still there.
        if update != self.sent or now - self.last >= 15:
            wire.send(self.sock, progress=update)
            self.sent, self.last = update, now


class Host:
    def __init__(self, folder, name, emit, *, address="127.0.0.1", run=None, tart=False):
        wire.prepare(folder)
        self.lock = (folder / "host.lock").open("a")
        fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.folder = folder
        settings = locations.host_settings(folder)
        self.sessions = settings.get("sessions", folder / "Sessions.noindex")
        if "sessions" not in settings:
            wire.prepare(self.sessions)
        journal = folder / "pending-folders.json"
        locations.cleanup(journal)
        self.engines = {"tart" if tart else "mac"}
        self.recorded = run is None
        self.name, self.emit = name, emit
        if tart:
            jobs.guest_image(False)
        self.run = run or partial(jobs.run_job, journal=journal)
        self.overrides = settings
        self.kept = mirror.Kept(folder / "Kept.noindex")
        # What the app says about itself: its version, sleep setting and whether it opens at login.
        self.app = {}
        self.tls, self.pin = wire.server_identity(folder)
        self.invite = None
        self.mutex = threading.RLock()
        self.stop = threading.Event()
        self.clients = wire.load(folder / "clients.json")
        self.active = {}
        # The picture of each client's own running test.
        self.frames = {}
        # The run each client has here, which passes on what it clicks and types.
        self.records = {}
        # Each of four clients may have a run, its pictures and a question open at once.
        self.slots = threading.BoundedSemaphore(12)
        self.execution = threading.Lock()
        self.workers = set()
        port = wire.load(folder / "port.json").get("port", 0)
        self.listener = socket.create_server((address, port), backlog=8)
        self.listener.settimeout(0.25)
        self.port = self.listener.getsockname()[1]
        wire.save(folder / "port.json", {"port": self.port})
        self.server = threading.Thread(target=self.accept, daemon=True)

    def start(self):
        self.server.start()
        self.publish()

    def publish(self, **extra):
        with self.mutex:
            clients = [{"id": key, "name": item["name"], "state": self.active.get(key, ("Ready",))[0],
                        "role": options.role(item)}
                       for key, item in self.clients.items()]
            self.emit(dict(port=self.port, pin=self.pin, clients=clients, engines=sorted(self.engines), **extra))

    def share(self, engines):
        """Change what is on without dropping pairings. A test on an engine turned off is stopped."""
        engines = set(engines)
        if not engines or not engines <= {"mac", "tart"}:
            raise ValueError("Unknown environment.")
        problem = {}
        if "tart" in engines - self.engines:
            try:
                jobs.guest_image(False)
            except (ValueError, OSError, RuntimeError, sp.SubprocessError) as error:
                engines.discard("tart")
                problem = {"problem": str(error)[:300]}
        with self.mutex:
            # With nothing left to share, keep what was on.
            self.engines = engines or self.engines
            for _, stop, engine in self.active.values():
                if engine and engine not in self.engines:
                    stop.set()
            self.publish(**problem)
        return problem.get("problem")

    def choose(self, request):
        """The sender may name an engine. Otherwise a test goes to a VM when that is on."""
        job, wanted = request.get("job"), request.get("engine")
        jobs.validate(job)
        if wanted not in (None, "mac", "tart"):
            raise ValueError("Invalid test request.")
        engine = wanted or ("tart" if "tart" in self.engines else "mac")
        if engine not in self.engines:
            raise ValueError(f"{'Tart VM' if engine == 'tart' else 'This Mac'} is off on the host. "
                             "Turn it on in Mac Build Tools there.")
        return engine

    def command(self, action, key=None):
        if action == "share":
            return self.share((key or "").split(","))
        if action == "app":
            self.app = {name: str(value)[:80] for name, value in json.loads(key).items()}
            return None
        if action == "clear":
            return self.clear()
        with self.mutex:
            if action == "invite":
                secret = secrets.token_hex(32)
                self.invite = (secret, time.monotonic() + 300)
                self.publish(invitation=wire.invitation(dict(pin=self.pin, host=self.name,
                                                            port=self.port, secret=secret)))
            elif action == "close":
                self.invite = None
                self.publish(expired=True)
            elif action == "role":
                client, name = key.split(":")
                if client in self.clients and name in options.ROLES:
                    clients = dict(self.clients, **{client: dict(self.clients[client], role=name)})
                    wire.save(self.folder / "clients.json", clients)
                    self.clients = clients
                    options.log(self.folder, "This Mac", f"{clients[client]['name']} is now {name}")
                    if client in self.active and "test" not in options.ROLES[name]:
                        self.active[client][1].set()
                self.publish()
            elif action in ("revoke", "cancel"):
                if key in self.active:
                    self.active[key][1].set()
                if action == "revoke":
                    if gone := self.clients.pop(key, None):
                        options.log(self.folder, "This Mac", f"Removed {gone['name']}")
                    wire.save(self.folder / "clients.json", self.clients)
                    self.kept.clear(key if gone else "none")
                self.publish()

    def pair(self, request):
        with self.mutex:
            secret = request.get("secret")
            name = request.get("name")
            if (not self.invite or time.monotonic() >= self.invite[1] or
                    not isinstance(secret, str) or not secrets.compare_digest(secret, self.invite[0])
                    or not isinstance(name, str) or not name.isprintable() or not 0 < len(name) <= 80):
                raise ValueError("Invitation expired or invalid.")
            self.invite = None
            key, token = secrets.token_hex(12), secrets.token_hex(32)
            clients = dict(self.clients)
            clients[key] = {"name": name, "hash": wire.digest(token.encode()), "role": options.DEFAULT_ROLE}
            wire.save(self.folder / "clients.json", clients)
            self.clients = clients
            options.log(self.folder, "This Mac", f"Paired {name}")
            self.publish(expired=True)
            return key, token

    def accept(self):
        while not self.stop.is_set():
            try:
                tcp, address = self.listener.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            ip = ipaddress.ip_address(address[0])
            if not (ip.is_private or ip.is_loopback) or not self.slots.acquire(False):
                tcp.close()
                continue
            worker = threading.Thread(target=self.handle, args=(tcp,), daemon=True)
            with self.mutex:
                self.workers.add(worker)
            worker.start()

    def shutdown(self):
        self.stop.set()
        self.listener.close()
        self.server.join()
        with self.mutex:
            workers = list(self.workers)
        for worker in workers:
            worker.join()
        self.lock.close()

    def handle(self, tcp):
        try:
            with tcp:
                tcp.settimeout(10)
                with self.tls.wrap_socket(tcp, server_side=True) as sock:
                    try:
                        request = wire.receive(sock)
                        if request.get("action") == "pair":
                            key, token = self.pair(request)
                            wire.send(sock, id=key, token=token)
                        elif request.get("action") == "options":
                            self.manage(sock, request)
                        elif request.get("action") == "picture":
                            self.picture(sock, request)
                        elif request.get("action") == "watch":
                            self.watch(sock, request)
                        else:
                            self.submit(sock, request)
                    except (ValueError, InterruptedError) as error:
                        # An app closed from here did not fail.
                        closed = isinstance(error, InterruptedError) and request.get("action") == "run"
                        wire.send(sock, error=str(error)[:300], **({"stopped": True} if closed else {}))
                    except (OSError, sp.SubprocessError, tarfile.TarError, RuntimeError, KeyError, TypeError):
                        wire.send(sock, error="Runner failed. Check the host’s Xcode setup and available storage.")
        except (OSError, ssl.SSLError):
            pass
        finally:
            with self.mutex:
                self.workers.discard(threading.current_thread())
            self.slots.release()

    def authorize(self, request, need):
        """Who is asking, if its role allows this. Call with the lock held."""
        key, token = request.get("id"), request.get("token")
        client = self.clients.get(key) if isinstance(key, str) else None
        if not client or not isinstance(token, str) or not secrets.compare_digest(
                client["hash"], wire.digest(token.encode())):
            raise ValueError("Access denied. Pair this Mac again.")
        name = options.role(client)
        if need not in options.ROLES[name]:
            raise ValueError(f"This Mac is a {name} there and cannot {'run tests' if need == 'test' else 'change settings'}. "
                             "Its owner can change that in Mac Build Tools, under Settings.")
        return key, client

    def picture(self, sock, request):
        """The last picture of the asker's own test. Asking is what keeps them being taken."""
        with self.mutex:
            key, _ = self.authorize(request, "test")
            frame = self.frames.get(key)
        data = b""
        if frame:
            frame.with_suffix(".watch").touch(mode=0o600)
            with contextlib.suppress(OSError):
                data = frame.read_bytes()
        if len(data) > pictures.LIMIT:
            data = b""
        wire.send(sock, size=len(data))
        sock.sendall(data)

    def watch(self, sock, request):
        """Each new picture of the asker's own open app, until the asker leaves or its run ends.

        What the asker clicks and types comes back on the same connection, and goes to that app alone."""
        sent, told, looked, used = None, 0, 0, None
        try:
            while not self.stop.is_set():
                ready = sock.pending() or select.select([sock], [], [], 0.05)[0]
                events = wire.receive(sock).get("input") if ready else None
                with self.mutex:
                    key, _ = self.authorize(request, "test")
                    if key not in self.active:
                        return
                    frame, put = self.frames.get(key), getattr(self.records.get(key), "input", None)
                if ready and not (isinstance(events, list) and len(events) <= 64 and all(isinstance(event, dict) for event in events)):
                    raise ValueError("Invalid input.")
                if events and put:
                    used = put
                    put(events)
                now, data = time.monotonic(), b""
                if frame:
                    if now - looked >= 1:
                        frame.with_suffix(".watch").touch(mode=0o600)
                        looked = now
                    with contextlib.suppress(OSError):
                        stamp = frame.stat().st_mtime_ns
                        if stamp != sent:
                            data, sent = frame.read_bytes(), stamp
                if len(data) > pictures.LIMIT:
                    data = b""
                # An empty one now and then tells the asker this Mac is still there.
                if data or now - told >= 2:
                    wire.send(sock, size=len(data), input=put is not None)
                    sock.sendall(data)
                    told = now
        finally:
            # A button still held down is let go when the asker leaves.
            if used:
                used([dict(kind="release")])

    def clear(self):
        # A run reads and writes the kept folders for as long as it holds this.
        if not self.execution.acquire(False):
            raise ValueError("A test is running. Clear the storage when it ends.")
        try:
            with self.mutex:
                # One sending its project works on its copy without holding that.
                if self.active:
                    raise ValueError("A test is running. Clear the storage when it ends.")
                self.kept.clear()
        finally:
            self.execution.release()

    def manage(self, sock, request):
        """Report this Mac, and for an admin change it first. A change names only what it changes."""
        changes, clear = request.get("changes"), request.get("clear") is True
        with self.mutex:
            key, client = self.authorize(request, "manage" if changes or clear else "view")
            client = dict(client)
        if changes:
            if not isinstance(changes, dict):
                raise ValueError("Invalid settings.")
            changes = dict(changes)
            # Check everything before changing anything.
            tart, display = changes.pop("tart", None), changes.pop("display", None)
            for name, value in changes.items():
                options.check(name, value)
            if tart not in (None, True, False):
                raise ValueError("Choose on or off for tart.")
            if display not in (None, "system", "computer", "display", "dim"):
                raise ValueError("Choose system, computer, display or dim for display.")
            if tart is False and self.engines == {"tart"}:
                raise ValueError("Tart VM is the only one on there. Turning it off would end the connection.")
            if changes:
                options.change(changes)
            if tart is not None and tart != ("tart" in self.engines):
                if problem := self.share(self.engines | {"tart"} if tart else self.engines - {"tart"}):
                    raise ValueError(problem)
                self.publish(applied=True)
            if display:
                self.app["display"] = display
                self.publish(display=display)
            options.log(self.folder, client["name"], ", ".join(
                f"{name} = {'on' if value is True else 'off' if value is False else value}" for name, value in request["changes"].items()))
        if clear:
            self.clear()
            options.log(self.folder, client["name"], "Cleared the kept copies and compile caches")
        wire.send(sock, **self.report(key))

    def report(self, key):
        with self.mutex:
            role = options.role(self.clients.get(key, {}))
            # Another Mac's test is counted, and not named.
            active = [dict(state=state, engine=engine, yours=owner == key) for owner, (state, _, engine) in self.active.items()]
            engines, app = sorted(self.engines), dict(self.app)
        answer = dict(role=role, options=options.read(), environments=engines, app=app, active=active, machine=options.machine(),
                      images=options.images(), storage=self.kept.usage(), runs=options.recent(key), name=self.name)
        if role == "admin":
            answer["changes"] = options.changes(self.folder)
        return answer

    @contextlib.contextmanager
    def reserve(self, request):
        stop = threading.Event()
        with self.mutex:
            key, _ = self.authorize(request, "test")
            if key in self.active or len(self.active) >= 4:
                raise ValueError("Runner busy. Each client can submit one job at a time.")
            self.active[key] = ("Receiving", stop, None)
            self.publish()
        try:
            yield key, lambda: stop.is_set() or self.stop.is_set()
        finally:
            with self.mutex:
                self.active.pop(key, None)
                self.frames.pop(key, None)
                self.records.pop(key, None)
                self.publish()

    def check_open(self, key):
        """An app stays open for hours, so nothing waits behind another client's."""
        with self.mutex:
            if any(state == OPEN for owner, (state, _, _) in self.active.items() if owner != key):
                raise ValueError("Another Mac has an app open there. Try again when it is closed.")

    def stage(self, key, status):
        with self.mutex:
            self.active[key] = (status, *self.active[key][1:])
            self.publish()

    def receive(self, sock, request, key, source, stopped, folder):
        """The whole project, or with a copy here only what differs from it."""
        listed = request.get("index")
        if folder is None:
            wire.copy_in(sock, source, request["size"], stopped)
            return
        copy = mirror.Mirror(folder)
        with tempfile.TemporaryFile(dir=self.sessions) as names, tempfile.TemporaryFile(dir=self.sessions) as fresh:
            wire.copy_in(sock, names, listed, stopped)
            names.seek(0)
            wanted = mirror.unpacked(names.read())
            missing = copy.missing(wanted)
            reply = mirror.packed(missing)
            wire.send(sock, missing=len(reply))
            sock.sendall(reply)
            # Packing a large project's files takes the sender longer than a message may.
            until = time.monotonic() + 900
            while not sock.pending() and not select.select([sock], [], [], 0.2)[0]:
                if stopped():
                    raise InterruptedError("Transfer stopped.")
                if time.monotonic() > until:
                    raise ValueError("Packing the project took too long. Try again.")
            size = wire.receive(sock).get("size")
            if type(size) is not int or not 0 <= size <= jobs.MAX_PROJECT or (not size and missing):
                raise ValueError("Invalid test request.")
            wire.copy_in(sock, fresh, size, stopped)
            copy.merge(wanted, missing, fresh, source, jobs.MAX_PROJECT)

    def execute(self, key, engine, job, source, output, cancelled, progress, settings, folder, project, opens=False):
        if not self.recorded:
            return self.run(job, source, output, self.sessions, cancelled)
        with self.mutex:
            name = self.clients.get(key, {}).get("name", "Paired Mac")
        with records.track(job, self.sessions, engine=engine, client=(key, name), opens=opens) as record:
            progress.record = record
            with self.mutex:
                self.frames[key] = record.frame
                self.records[key] = record
            if settings["wait"]:
                options.wait_for_builds(cancelled, record)
            code, log = self.run(job, source, output, self.sessions, cancelled, record=record,
                                 tart=engine == "tart", overrides={} if engine == "tart" else self.overrides,
                                 count=min(settings["jobs"], os.cpu_count() or 2), key=project,
                                 kept=folder if settings["cache"] and engine == "mac" else None, **({"opens": True} if opens else {}))
            record.finish(code)
            return code, log

    def submit(self, sock, request):
        with self.reserve(request) as (key, stopped):
            size, job = request.get("size"), request.get("job")
            only, opens = (request.get("action") == name for name in ("mirror", "run"))
            if (request.get("action") not in ("test", "mirror", "run") or type(size) is not int or not 0 < size <= jobs.MAX_PROJECT):
                raise ValueError("Invalid test request.")
            settings, listed = options.read(), request.get("index")
            mirrored = listed is not None and settings["mirror"]
            if listed is not None and (type(listed) is not int or not 0 < listed <= mirror.MAX_INDEX):
                raise ValueError("Invalid test request.")
            repository = mirror.valid_key(request.get("repository")) if listed is not None else wire.digest(repr(job).encode())[:32]
            if only and not mirrored:
                raise ValueError("Keeping a copy of projects is off on the other Mac.")
            engine = None
            if not only:
                with self.mutex:
                    engine = self.choose(dict(request, engine="mac") if opens else request)
                    self.active[key] = (*self.active[key][:2], engine)
                if opens and not pictures.allowed():
                    raise ValueError("The other Mac cannot show the app’s window yet. There, open This Mac in Mac Build Tools "
                                     "and choose Allow Screen Recording.")
            if not only:
                self.check_open(key)
            # The project keeps one build path, which no other client's project shares.
            project = wire.digest(f"{key}/{repository}".encode())[:32]
            keeps = mirrored or (settings["cache"] and engine == "mac")
            folder = self.kept.place(key, repository) if keeps else None
            with tempfile.TemporaryFile(dir=self.sessions) as source, tempfile.TemporaryFile(dir=self.sessions) as output:
                wire.send(sock, ready=True, engine=engine, **({"mirror": True} if mirrored else {}))
                self.receive(sock, request, key, source, stopped, folder if mirrored else None)
                if only:
                    wire.send(sock, mirrored=True)
                    return
                self.stage(key, "Queued")
                deadline = time.monotonic() + 2400
                progress = Progress(sock, request.get("progress") is True)

                def cancelled():
                    # No further input is expected after the upload.
                    progress.tick()
                    return (stopped() or time.monotonic() >= deadline or sock.pending() > 0
                            or bool(select.select([sock], [], [], 0)[0]))

                while not self.execution.acquire(timeout=0.2):
                    if cancelled():
                        raise InterruptedError("Queue cancelled.")
                    self.check_open(key)
                try:
                    if cancelled():
                        raise InterruptedError("Cancelled.")
                    self.stage(key, OPEN if opens else "Testing")
                    # Waiting here has its own limit, and is not taken from the test's time.
                    deadline = time.monotonic() + (OPEN_LIMIT if opens else 2400) + (options.WAIT_LIMIT if settings["wait"] else 0)
                    code, log = self.execute(key, engine, job, source, output, cancelled, progress, settings, folder, project, opens)
                finally:
                    if folder:
                        with self.mutex:
                            self.kept.prune(settings["storageGB"] << 30, using=self.active.keys() - {key})
                    self.execution.release()
                if cancelled():
                    raise InterruptedError("Cancelled.")
                self.stage(key, "Returning results")
                # A pass is confirmed by its result bundle, so one without it had a bundle too large to send.
                wire.send(sock, code=code, log=len(log), result=output.tell(), large=code == 0 and not output.tell())
                sock.sendall(log)
                wire.copy_out(sock, output)


def serve(name, *, tart=False):
    def emit(message):
        with contextlib.suppress(BrokenPipeError):
            print(json.dumps(message), flush=True)

    if os.getuid() == 0:
        raise ValueError("Run as the logged-in test user.")
    host = Host(wire.BASE / "Host", name, emit, address="0.0.0.0", tart=tart)
    host.start()
    try:
        # The app owns the sole writer. A lost app cancels tests and stops sharing.
        for line in sys.stdin:
            control = json.loads(line)
            try:
                host.command(control["action"], control.get("id"))
            except ValueError as error:
                host.publish(problem=str(error)[:300])
    finally:
        host.shutdown()
