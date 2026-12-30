"""Private control pipe from TestRelay.app and a bounded, paired test host."""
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

from runner_devices import Devices, XcodeDevices
import runner_jobs as jobs
import runner_locations as locations
import runner_wire as wire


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
        self.engine = "tart" if tart else "mac"
        self.name, self.emit = name, emit
        if tart:
            jobs.guest_image(False)
            self.devices = None
            self.run = partial(jobs.run_job, overrides={}, journal=journal, tart=True)
        else:
            self.devices = Devices(folder, XcodeDevices(jobs.installed_environment(settings.get("xcode"))))
            self.devices.cleanup()
            self.run = run or partial(jobs.run_job, overrides=settings, journal=journal)
        self.tls, self.pin = wire.server_identity(folder)
        self.invite = None
        self.mutex = threading.RLock()
        self.stop = threading.Event()
        self.clients = wire.load(folder / "clients.json")
        self.active = {}
        self.slots = threading.BoundedSemaphore(8)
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
            clients = [{"id": key, "name": item["name"], "state": self.active.get(key, ("Ready",))[0]}
                       for key, item in self.clients.items()]
            self.emit(dict(port=self.port, pin=self.pin, clients=clients, **extra))

    def command(self, action, key=None):
        with self.mutex:
            if action == "invite":
                secret = secrets.token_hex(32)
                self.invite = (secret, time.monotonic() + 300)
                self.publish(invitation=wire.invitation(dict(pin=self.pin, host=self.name,
                                                            port=self.port, secret=secret)))
            elif action == "close":
                self.invite = None
                self.publish(expired=True)
            elif action in ("revoke", "cancel"):
                if key in self.active:
                    self.active[key][1].set()
                if action == "revoke":
                    self.clients.pop(key, None)
                    wire.save(self.folder / "clients.json", self.clients)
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
            clients[key] = {"name": name, "hash": wire.digest(token.encode())}
            wire.save(self.folder / "clients.json", clients)
            self.clients = clients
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
                        else:
                            self.submit(sock, request)
                    except (ValueError, InterruptedError) as error:
                        wire.send(sock, error=str(error)[:300])
                    except (OSError, sp.SubprocessError, tarfile.TarError, RuntimeError, KeyError, TypeError):
                        wire.send(sock, error="Runner failed. Check the host’s Xcode setup and available storage.")
        except (OSError, ssl.SSLError):
            pass
        finally:
            with self.mutex:
                self.workers.discard(threading.current_thread())
            self.slots.release()

    @contextlib.contextmanager
    def reserve(self, request):
        key, token = request.get("id"), request.get("token")
        stop = threading.Event()
        with self.mutex:
            client = self.clients.get(key) if isinstance(key, str) else None
            if not client or not isinstance(token, str) or not secrets.compare_digest(
                    client["hash"], wire.digest(token.encode())):
                raise ValueError("Access denied. Pair this Mac again.")
            if key in self.active or len(self.active) >= 4:
                raise ValueError("Runner busy. Each client can submit one job at a time.")
            self.active[key] = ("Receiving", stop)
            self.publish()
        try:
            yield key, lambda: stop.is_set() or self.stop.is_set()
        finally:
            with self.mutex:
                self.active.pop(key, None)
                self.publish()

    def stage(self, key, status):
        with self.mutex:
            self.active[key] = (status, self.active[key][1])
            self.publish()

    def submit(self, sock, request):
        with self.reserve(request) as (key, stopped):
            size, job = request.get("size"), request.get("job")
            if request.get("action") != "test" or type(size) is not int or not 0 < size <= jobs.MAX_PROJECT:
                raise ValueError("Invalid test request.")
            jobs.validate(job)
            with tempfile.TemporaryFile(dir=self.sessions) as source, tempfile.TemporaryFile(dir=self.sessions) as output:
                wire.send(sock, ready=True, engine=self.engine)
                wire.copy_in(sock, source, size, stopped)
                self.stage(key, "Queued")
                deadline = time.monotonic() + 2400

                def cancelled():
                    # No further input is expected after the upload.
                    return (stopped() or time.monotonic() >= deadline or sock.pending() > 0
                            or bool(select.select([sock], [], [], 0)[0]))

                while not self.execution.acquire(timeout=0.2):
                    if cancelled():
                        raise InterruptedError("Queue cancelled.")
                try:
                    if cancelled():
                        raise InterruptedError("Cancelled.")
                    self.stage(key, "Testing")
                    code, log = self.run(job, source, output, self.sessions, cancelled, self.devices)
                finally:
                    self.execution.release()
                if cancelled():
                    raise InterruptedError("Cancelled.")
                self.stage(key, "Returning results")
                wire.send(sock, code=code, log=len(log), result=output.tell())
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
            host.command(control["action"], control.get("id"))
    finally:
        host.shutdown()
