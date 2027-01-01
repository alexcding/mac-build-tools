"""Opening an app for another Mac. The apps here are small scripts, and no window is shown."""
import contextlib
import io
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import network  # noqa: E402
import runner_host  # noqa: E402
import runner_jobs as jobs  # noqa: E402
import runner_pictures as pictures  # noqa: E402
import runner_records as records  # noqa: E402
import runner_wire as wire  # noqa: E402

JOB = dict(project="Demo.xcodeproj", scheme="Demo", plan="", ios="", os="")
SCHEME = """<Scheme><LaunchAction><BuildableProductRunnable><BuildableReference BuildableName="Shown.app"/></BuildableProductRunnable>
<CommandLineArguments><CommandLineArgument argument="--data '$(SRCROOT)/a b'" isEnabled="YES"/><CommandLineArgument argument="--no" isEnabled="NO"/></CommandLineArguments>
<EnvironmentVariables><EnvironmentVariable key="MODE" value="demo" isEnabled="YES"/><EnvironmentVariable key="OFF" value="1" isEnabled="NO"/></EnvironmentVariables>
</LaunchAction></Scheme>"""


def app(folder, name, script="#!/bin/sh\n"):
    program = folder / name / "Contents/MacOS/run"
    program.parent.mkdir(parents=True)
    program.write_text(script)
    program.chmod(0o700)
    (folder / name / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "run"}))
    return program


class OpenTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def test_the_schemes_own_app_and_arguments_are_used(self):
        project, products = self.root / "project", self.root / "Products"
        container = project / "mac/Demo.xcodeproj"
        folder = container / "xcshareddata/xcschemes"
        folder.mkdir(parents=True)
        shown = app(products / "Debug", "Shown.app")
        app(products / "Debug", "Other.app")
        app(products / "Debug", "Shown-Runner.app")
        (folder / "Demo.xcscheme").write_text(SCHEME)
        command, values = jobs.launch(project, container, "Demo", products)
        self.assertEqual(command, [str(shown), "--data", f"{project}/mac/a b"])
        self.assertEqual(values, {"MODE": "demo"})
        # Two apps and nothing that says which.
        with self.assertRaisesRegex(ValueError, "does not run a Mac app"):
            jobs.launch(project, container, "Unknown", products)

    def test_an_iphone_app_opens_on_a_simulator_of_its_own(self):
        project, products = self.root / "project", self.root / "Products"
        container = project / "Demo.xcodeproj"
        container.mkdir(parents=True)
        phone = products / "Debug-iphonesimulator/Demo.app"
        phone.mkdir(parents=True)
        (phone / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.example.demo"}))
        did, seen = [], {}

        @contextlib.contextmanager
        def made(env, model, version):
            did.append(("made", model, version))
            try:
                yield "UDID"
            finally:
                did.append("deleted")

        @contextlib.contextmanager
        def booted(env, udid):
            yield lambda cancelled: did.append("ready")

        def run_app(command, env, *rest):
            seen.update(command=command, shows=record.shows)
            raise InterruptedError("App closed.")
        record = type("Record", (), {"phase": lambda self, name: did.append(name), "feed": None, "shows": None})()
        paths = type("Paths", (), {"root": self.root, "products": products, "xcode": self.root, "packages": self.root})()
        with patch.object(jobs.simulator, "device", made), patch.object(jobs.simulator, "booted", booted), \
                patch.object(jobs.simulator, "helper", return_value="HELPER"), patch.object(jobs, "installed_environment", return_value={}), \
                patch.object(jobs.simulator, "simctl", side_effect=lambda env, *words: did.append(words)), patch.object(jobs, "run_app", run_app), \
                patch.object(jobs, "run_child", return_value=(0, b"")), patch.object(jobs, "xcode_arguments", return_value=[]), \
                self.assertRaises(InterruptedError):
            jobs.open_app(dict(JOB, ios="iPhone 17"), paths, {}, project, container, lambda: False, record, 2, None)
        self.assertEqual(did, ["Building", ("made", "iPhone 17", ""), "ready", ("install", "UDID", str(phone)), "Open", "deleted"])
        self.assertEqual(seen, dict(command=["/usr/bin/xcrun", "simctl", "launch", "--console", "UDID", "com.example.demo"],
                                    shows=(["_sim-live", "HELPER", "UDID"], {})))
        self.assertIsNone(record.shows)
        # Named otherwise in this configuration, beside the same app for a Mac.
        mac = app(products / "Debug", "Demo Dev.app")
        phone.rename(phone.with_name("Demo Dev.app"))
        (container / "xcshareddata/xcschemes").mkdir(parents=True)
        (container / "xcshareddata/xcschemes/Demo.xcscheme").write_text(SCHEME)
        self.assertEqual(jobs.built(project, container, "Demo", products, phone=True)[0], phone.with_name("Demo Dev.app"))
        self.assertEqual(jobs.launch(project, container, "Demo", products)[0][0], str(mac))
        jobs.shutil.rmtree(products / "Debug")
        # A phone's app is not taken for a Mac's.
        with self.assertRaisesRegex(ValueError, "does not run a Mac app"):
            jobs.launch(project, container, "Demo", products)

    def test_a_stop_closes_the_app_and_what_it_started(self):
        name = "mc-0123456789abcdef.noindex"
        folder = self.root / name
        helper = app(folder, "Helper.app", "#!/bin/sh\nwhile :; do sleep 0.2; done\n")
        shown = app(folder, "Shown.app", f"#!/bin/sh\n/usr/bin/python3 -c 'import os,sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' '{helper}' &\n"
                    f"trap 'echo closed > {self.root}/closed; exit 0' TERM\nwhile :; do sleep 0.1; done\n")
        started = time.monotonic()

        def running():
            return jobs.sp.run(["/usr/bin/pgrep", "-f", name], capture_output=True).returncode == 0
        with self.assertRaises(InterruptedError):
            jobs.run_app([str(shown)], dict(PATH="/usr/bin:/bin"), folder, name, lambda: time.monotonic() - started > 1.5)
        self.assertEqual((self.root / "closed").read_text(), "closed\n")
        self.assertFalse(running())

    def test_an_app_that_quits_gives_its_code_and_last_output(self):
        shown = app(self.root, "Shown.app", "#!/bin/sh\nhead -c 3000000 /dev/zero | tr '\\0' x\necho end\nexit 3\n")
        code, output = jobs.run_app([str(shown)], dict(PATH="/usr/bin:/bin"), self.root, "mc-none-of-these", lambda: False)
        self.assertEqual(code, 3)
        self.assertTrue(output.endswith(b"end\n") and len(output) <= 1 << 20)

    def test_forgetting_the_chosen_server_brings_tests_back_here(self):
        with patch.object(wire, "BASE", self.root), patch.object(Path, "home", return_value=self.root), \
                contextlib.redirect_stdout(io.StringIO()):
            (self.root / "Runners").mkdir()
            for name in ("mini", "studio"):
                (self.root / "Runners" / f"{name}.json").write_text("{}")
            (self.root / "agents-host").write_text("mini\n")
            network.main(["forget", "studio"])
            self.assertEqual(network.selected_server(), "mini")
            network.main(["forget", "mini"])
            self.assertIsNone(network.selected_server())


class HostTests(unittest.TestCase):
    """A real host on this Mac's loopback address."""
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        base = patch.object(wire, "BASE", self.root)
        base.start()
        self.addCleanup(base.stop)
        self.host = runner_host.Host(self.root / "Host", "localhost", lambda _: None)
        self.host.start()
        self.addCleanup(self.host.shutdown)
        self.host.command("invite")
        with self.connect() as sock:
            wire.send(sock, action="pair", secret=self.host.invite[0], name="Air")
            reply = wire.receive(sock)
        self.peer = dict(host="127.0.0.1", port=self.host.port, pin=self.host.pin, id=reply["id"], token=reply["token"])

    def connect(self):
        return wire.connect(dict(host="127.0.0.1", port=self.host.port, pin=self.host.pin))

    def open(self, key):
        run = self.host.active[key + ":RUN"] = runner_host.Run(key, True)
        run.state, run.engine, run.needs, run.running = runner_host.OPEN, "mac", {"screen"}, True
        return run

    def test_the_address_it_listens_on_is_tried_first(self):
        six, four = (wire.socket.AF_INET6, wire.socket.SOCK_STREAM, 6, ""), (wire.socket.AF_INET, wire.socket.SOCK_STREAM, 6, "")
        found = [(*six, ("::1", self.host.port, 0, 0)), (*six, ("::1", 1, 0, 0)), (*four, ("127.0.0.1", self.host.port))]
        made, real = [], wire.socket.socket
        with patch.object(wire.socket, "getaddrinfo", return_value=found), \
                patch.object(wire.socket, "socket", side_effect=lambda family, kind: made.append(family) or real(family, kind)):
            wire.reach("mini.local", self.host.port).close()
        self.assertEqual(made, [wire.socket.AF_INET])

    def test_an_address_that_never_answers_holds_nothing_up(self):
        real, full = wire.socket.socket, os.pipe()
        os.set_blocking(full[1], False)
        with contextlib.suppress(BlockingIOError):
            while True:
                os.write(full[1], b"x" * 4096)

        class Silent(real):
            def connect_ex(self, address):
                self.silent = address[0] == "127.0.0.0"
                return wire.errno.EINPROGRESS if self.silent else super().connect_ex(address)

            def fileno(self):
                return full[1] if getattr(self, "silent", False) else super().fileno()

        try:
            found = [(wire.socket.AF_INET, wire.socket.SOCK_STREAM, 6, "", (host, self.host.port)) for host in ("127.0.0.0", "127.0.0.1")]
            with patch.object(wire.socket, "getaddrinfo", return_value=found), patch.object(wire.socket, "socket", Silent):
                began = time.monotonic()
                wire.reach("mini.local", self.host.port).close()
                self.assertLess(time.monotonic() - began, 1)
            with patch.object(wire.socket, "getaddrinfo", return_value=found[:1]), patch.object(wire.socket, "socket", Silent), \
                    self.assertRaisesRegex(OSError, "does not answer"):
                wire.reach("mini.local", self.host.port, patience=0.3)
            with patch.object(wire.socket, "getaddrinfo", return_value=[(wire.socket.AF_INET, wire.socket.SOCK_STREAM, 6, "", ("127.0.0.1", 1))]), \
                    self.assertRaises(ConnectionRefusedError):
                wire.reach("mini.local", 1)
        finally:
            for end in full:
                os.close(end)

    def test_no_app_is_opened_where_its_window_cannot_be_shown(self):
        with patch.object(pictures, "allowed", return_value=False), self.connect() as sock:
            wire.send(sock, action="run", id=self.peer["id"], token=self.peer["token"], job=JOB, size=10)
            self.assertIn("Allow Screen Recording", wire.receive(sock)["error"])

    def test_a_simulator_needs_no_screen(self):
        with patch.object(pictures, "allowed", return_value=False), self.connect() as sock:
            with self.host.mutex:
                self.open("other")
            wire.send(sock, action="run", id=self.peer["id"], token=self.peer["token"], job=dict(JOB, ios="iPhone 17"), size=10)
            self.assertIs(wire.receive(sock).get("ready"), True)
        self.host.active.pop("other:RUN")

    def shown(self, script):
        """An open app of the asker's, whose video is what the script says instead."""
        tool = self.root / "mbt"
        tool.write_text("#!/usr/bin/python3\n" + script)
        tool.chmod(0o700)
        with self.host.mutex:
            run = self.open(self.peer["id"])
            run.record = type("Record", (), {"shows": (["_app-live", self.root], {"PATH": "/usr/bin:/bin"})})()
        place = patch.object(pictures, "tool", return_value=tool)
        place.start()
        self.addCleanup(place.stop)
        return run

    @contextlib.contextmanager
    def viewer(self):
        """The page's end: a pipe of video, and one for its clicks."""
        video, sink = os.pipe()
        source, clicks = os.pipe()
        worker = threading.Thread(target=lambda: (pictures.view(self.peer, "RUN", source, sink), os.close(sink)), daemon=True)
        worker.start()
        try:
            yield video, clicks
        finally:
            os.close(clicks)
            worker.join(10)
            self.assertFalse(worker.is_alive())
            os.close(source)
            os.close(video)

    def read(self, pipe, count):
        data = b""
        while len(data) < count and (block := os.read(pipe, count - len(data))):
            data += block
        return data

    def test_video_comes_whole_and_clicks_go_back(self):
        ended = self.root / "ended"
        # A megabyte at once, then an echo of each line, and a word as its input closes.
        self.shown(f"""import os, sys
os.write(1, b"v" * 65536)
for _ in range(15): os.write(1, b"v" * 65536)
for line in sys.stdin.buffer: os.write(1, line)
open({str(ended)!r}, "w").close()
""")
        with self.viewer() as (video, clicks):
            self.assertEqual(self.read(video, 1 << 20), b"v" * (1 << 20))
            for line in (b'{"kind":"down"}\n', b'{"kind":"up"}\n'):
                began = time.monotonic()
                os.write(clicks, line)
                self.assertEqual(self.read(video, len(line)), line)
                self.assertLess(time.monotonic() - began, 0.2)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and not ended.exists():
            time.sleep(0.02)
        self.assertTrue(ended.exists())

    def test_video_ends_with_the_app_or_the_pairing(self):
        for end in (lambda: self.host.active.clear(), lambda: self.host.clients.clear()):
            self.shown("import os, sys\nos.write(1, b'v')\nsys.stdin.read()\n")
            with self.viewer() as (video, _):
                self.assertEqual(self.read(video, 1), b"v")
                with self.host.mutex:
                    end()
                self.assertEqual(os.read(video, 1), b"")

    def test_video_is_for_the_asker_alone_and_while_an_app_is_open(self):
        def asked(**fields):
            with self.connect() as sock:
                wire.send(sock, action="watch", id=self.peer["id"], token=self.peer["token"], run="RUN", **fields)
                return wire.receive(sock)["error"]
        self.assertIn("No app is open", asked(video=1))
        self.shown("")
        self.assertIn("Update Mac Build Tools on this Mac", asked())
        with self.connect() as sock:
            wire.send(sock, action="watch", id=self.peer["id"], token="wrong", video=1)
            self.assertIn("Access denied", wire.receive(sock)["error"])

    def test_an_app_closed_there_did_not_fail_here(self):
        with patch.object(self.host, "submit", side_effect=InterruptedError("App closed.")):
            for action, error in (("run", InterruptedError), ("test", ValueError)):
                with self.connect() as sock, self.assertRaises(error):
                    wire.send(sock, action=action)
                    network.response(sock)

    def test_a_blocked_network_says_what_to_check(self):
        with patch.object(wire, "reach", side_effect=OSError(65, "No route to host")), \
                self.assertRaisesRegex(OSError, "^Can’t reach the other Mac.*Local Network"), self.connect():
            pass

    def test_a_run_waits_for_the_one_it_replaces(self):
        key = self.peer["id"]
        with self.host.mutex:
            self.open(key)
        request = dict(action="run", id=key, token=self.peer["token"], size=1, job=JOB)
        with self.assertRaisesRegex(records.Busy, "is open there"), network.admitted(self.peer, request, patience=0):
            pass
        threading.Timer(1, self.host.active.clear).start()
        # Free again, it is asked once more and answers for itself.
        with patch.object(pictures, "allowed", return_value=False), self.assertRaisesRegex(ValueError, "Allow Screen Recording"), network.admitted(self.peer, request):
            pass

    def test_nothing_waits_behind_another_clients_app(self):
        with self.host.mutex:
            self.open("other")
        with patch.object(pictures, "allowed", return_value=True), self.connect() as sock:
            wire.send(sock, action="run", id=self.peer["id"], token=self.peer["token"], job=JOB, size=10)
            self.assertIn("has an app open", wire.receive(sock)["error"])

    def test_storage_in_use_by_another_client_stays(self):
        kept = self.host.kept
        for client in ("a", "b"):
            (kept.place(client, "one") / "data").write_bytes(b"x" * 50000)
        kept.prune(0, using=lambda: {kept.place("b", "one")})
        self.assertEqual([folder.parent.name for _, _, folder in kept.entries()], ["b"])
        with self.host.mutex:
            self.host.active["b"] = runner_host.Run("b", False)
        with self.assertRaisesRegex(ValueError, "Clear the storage"):
            self.host.clear()


if __name__ == "__main__":
    unittest.main()
