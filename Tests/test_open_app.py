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

    def test_no_app_is_opened_where_its_window_cannot_be_shown(self):
        with patch.object(pictures, "allowed", return_value=False), self.connect() as sock:
            wire.send(sock, action="run", id=self.peer["id"], token=self.peer["token"], job=JOB, size=10)
            self.assertIn("Allow Screen Recording", wire.receive(sock)["error"])

    def test_new_pictures_arrive_and_only_for_the_asker(self):
        theirs, mine = self.root / "theirs.jpg", self.root / "mine.jpg"
        with self.host.mutex:
            self.open(self.peer["id"]).frame = theirs
        mine.with_suffix(".watch").touch()
        with pictures.stream(self.peer, mine):
            for text in (b"one", b"two"):
                part = self.root / "new"
                part.write_bytes(text)
                os.replace(part, theirs)
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline and not (mine.exists() and mine.read_bytes() == text):
                    time.sleep(0.02)
                self.assertEqual(mine.read_bytes(), text)
        self.assertTrue(theirs.with_suffix(".watch").exists())
        with self.connect() as sock:
            wire.send(sock, action="watch", id=self.peer["id"], token="wrong")
            self.assertIn("Access denied", wire.receive(sock)["error"])

    def test_clicks_reach_the_askers_app_and_a_held_button_is_let_go(self):
        mine, got = self.root / "mine.jpg", []
        run = type("Run", (), {"input": lambda _, events: got.extend(events)})()
        with self.host.mutex:
            self.open(self.peer["id"]).record = run
        mine.with_suffix(".watch").touch()
        pipe = mine.with_suffix(".input")

        def until(done):
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and not done():
                time.sleep(0.02)
            self.assertTrue(done())
        with pictures.stream(self.peer, mine):
            until(pipe.exists)
            self.assertEqual(pipe.stat().st_mode & 0o777, 0o600)
            with open(pipe, "wb", buffering=0) as page:
                page.write(b'{"kind":"down"}\nnot input\n{"kind":"up"}\n')
            until(lambda: len(got) == 2)
            self.assertEqual([event["kind"] for event in got], ["down", "up"])
        until(lambda: got[-1]["kind"] == "release")
        self.assertFalse(pipe.exists())
        # Input that is none ends the connection, and reaches nothing.
        with self.connect() as sock:
            wire.send(sock, action="watch", id=self.peer["id"], token=self.peer["token"])
            wire.send(sock, input="down")
            reply = wire.receive(sock)
            while "error" not in reply:
                reply = wire.receive(sock)
            self.assertIn("Invalid input", reply["error"])

    def test_an_app_closed_there_did_not_fail_here(self):
        with patch.object(self.host, "submit", side_effect=InterruptedError("App closed.")):
            for action, error in (("run", InterruptedError), ("test", ValueError)):
                with self.connect() as sock, self.assertRaises(error):
                    wire.send(sock, action=action)
                    network.response(sock)

    def test_a_blocked_network_says_what_to_check(self):
        with patch.object(wire.socket, "create_connection", side_effect=OSError(65, "No route to host")), \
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

    def test_no_pipe_is_made_where_the_app_takes_no_input(self):
        mine = self.root / "mine.jpg"
        with self.host.mutex:
            self.open(self.peer["id"])
        mine.with_suffix(".watch").touch()
        with pictures.stream(self.peer, mine):
            time.sleep(1)
            self.assertFalse(mine.with_suffix(".input").exists())


if __name__ == "__main__":
    unittest.main()
