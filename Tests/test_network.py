"""No real simulator, LAN listener, Xcode GUI or persistent runner data."""
import concurrent.futures
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from Scripts import network
import runner_jobs as jobs
import runner_host
import runner_mirror
import runner_options
import runner_wire as wire

PHONE = dict(project="Demo.xcodeproj", scheme="Demo", plan="", ios="iPhone 18 Pro", os="27.3")
MAC = dict(PHONE, ios="", os="")


def archive(entries):
    result = io.BytesIO()
    with tarfile.open(mode="w:gz", fileobj=result) as tar:
        for filename, body in entries.items():
            info = tarfile.TarInfo(filename)
            if isinstance(body, str):
                info.type, info.linkname = tarfile.SYMTYPE, body
                tar.addfile(info)
            else:
                info.size = len(body)
                tar.addfile(info, io.BytesIO(body))
    result.seek(0)
    return result


def pack(out, _=None):
    out.write(archive({"Demo.xcodeproj/project.pbxproj": b"data"}).getvalue())


class SessionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def test_native_ios_uses_only_its_own_simulator(self):
        layout = jobs.locations.Layout(self.root)
        args = jobs.xcode_arguments(PHONE, layout, device="MADE")
        self.assertIn("platform=iOS Simulator,id=MADE", args)
        self.assertEqual(args[args.index("-parallel-testing-enabled") + 1], "NO")
        self.assertNotIn("CODE_SIGN_IDENTITY=-", args)
        for job, device in ((PHONE, None), (MAC, "MADE")):
            with self.assertRaisesRegex(ValueError, "of its own"):
                jobs.xcode_arguments(job, layout, device=device)

    def test_environment_and_clean_on_failure(self):
        seen = []
        def fail(args, root, env, cancelled, **_):
            for key in ("TMPDIR", "HOME", "CLANG_MODULE_CACHE_PATH", "SWIFT_MODULECACHE_PATH"):
                self.assertTrue(Path(env[key]).is_relative_to(root))
            self.assertNotIn("SECRET_IN_TEST", env)
            self.assertTrue((root / "project" / "Demo.xcodeproj" / "project.pbxproj").is_file())
            seen.append(root)
            return 65, b"failure"
        with patch.dict(os.environ, SECRET_IN_TEST="no"), patch.object(jobs, "run_child", fail):
            for _ in range(2):
                code, output = jobs.run_job(MAC, archive({"Demo.xcodeproj/project.pbxproj": b"data"}),
                                            io.BytesIO(), self.root, lambda: False)
                self.assertEqual((code, output), (65, b"failure"))
                self.assertEqual(list(self.root.iterdir()), [])
        self.assertNotEqual(*seen)

    def test_vm_job_does_not_use_host_devices_or_fallback(self):
        def guest(args, root, env, cancelled, *, tart):
            self.assertTrue(tart)
            self.assertEqual(args[-2], "_guest")
            self.assertEqual(json.loads(args[-1]), PHONE)
            self.assertTrue((root / "snapshot.tar.gz").is_file())
            return 65, b"guest failure"
        with patch.object(jobs, "guest_image") as image, patch.object(jobs, "run_child", guest), \
                patch.object(jobs, "wait_for_vm"):
            result = jobs.run_job(PHONE, archive({"Demo.xcodeproj/project.pbxproj": b"data"}),
                                  io.BytesIO(), self.root, lambda: False, tart=True)
            image.assert_called_once_with(PHONE["ios"])
            self.assertEqual(result, (65, b"guest failure"))
        self.assertEqual(list(self.root.iterdir()), [])

    def test_missing_template_stops_before_launch(self):
        with patch.object(jobs, "guest_image", side_effect=ValueError("no image")), \
                patch.object(jobs, "run_child") as child:
            with self.assertRaisesRegex(ValueError, "no image"):
                jobs.run_job(MAC, archive({"Demo.xcodeproj/project.pbxproj": b"data"}),
                             io.BytesIO(), self.root, lambda: False, tart=True)
            child.assert_not_called()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_guest_destinations(self):
        self.assertIn("platform=macOS", jobs.guest_command(MAC))
        self.assertIn("CODE_SIGN_IDENTITY=-", jobs.guest_command(MAC))
        self.assertNotIn("CODE_SIGN_IDENTITY=-", jobs.guest_command(PHONE))
        self.assertIn("CODE_SIGN_IDENTITY=-", jobs.xcode_arguments(MAC, jobs.locations.Layout(self.root)))
        args = jobs.guest_command(dict(PHONE, plan="UI checks"))
        self.assertIn("platform=iOS Simulator,name=iPhone 18 Pro,OS=27.3", args)
        self.assertIn("UI checks", args)
        self.assertIn("/private/tmp/macbuildtools-tests/Tests.xcresult", args)
        with self.assertRaises(ValueError):
            jobs.guest_command(dict(PHONE, ios="Phone,id=other"))

    def test_bad_archives(self):
        for entry in [{"../escape": b""}, {"/absolute": b""}, {"a": "../escape", "b": b"x"},
                      {"symlink": "dir", "symlink/file": b"x"}, {"a": "a", "b": b"x"}]:
            with tempfile.TemporaryDirectory(dir=self.root) as folder:
                with self.assertRaises((ValueError, RuntimeError, FileExistsError)):
                    jobs.unpack(archive(entry), Path(folder))
        with self.assertRaises(ValueError):
            jobs.unpack(archive({"Tests.xcresult/file": "x"}), self.root, result=True)

    def test_cancel_child(self):
        (self.root / "project").mkdir()
        start = time.monotonic()
        with self.assertRaises(InterruptedError):
            jobs.run_child(["/bin/sleep", "30"], self.root, {}, lambda: time.monotonic() - start > 0.2)
        self.assertLess(time.monotonic() - start, 3)

    def test_invalid_options(self):
        for bad in (dict(PHONE, project="/tmp/Demo.xcodeproj"), dict(PHONE, scheme="-help"),
                    dict(PHONE, injected="test"), dict(PHONE, project="../Demo.xcworkspace")):
            with self.assertRaises(ValueError):
                jobs.validate(bad)

    def test_an_oversized_result_keeps_the_outcome_and_log(self):
        def child(args, root, env, cancelled, **_):
            (root / jobs.RESULT).mkdir()
            (root / jobs.RESULT / "data").write_bytes(b"x" * 100)
            return 0, b"All passed"
        output = io.BytesIO()
        with patch.object(jobs, "MAX_RESULT", 50), patch.object(jobs, "run_child", child), patch.object(jobs, "check_summary"):
            code, log = jobs.run_job(MAC, archive({"Demo.xcodeproj/project.pbxproj": b"data"}), output, self.root, lambda: False)
        self.assertEqual((code, output.getvalue()), (0, b""))
        self.assertTrue(log.startswith(b"All passed") and b"not kept" in log)

    def test_no_tests_cannot_pass(self):
        with patch.object(sp, "check_output", return_value=b'{"result":"Passed","failedTests":0,"passedTests":0}'):
            with self.assertRaises(ValueError):
                jobs.check_summary(self.root, {})


class NetworkTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.root = Path(cls.tmp.name)
        wire.server_identity(cls.root)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def setUp(self):
        base = patch.object(wire, "BASE", self.root / "Base")
        base.start()
        self.addCleanup(base.stop)
        # Submissions leave a run record. Keep it out of this Mac's own list.
        folder = patch.object(network.records, "directory", return_value=self.root / "Runs")
        folder.start()
        self.addCleanup(folder.stop)
        for target, name, value in ((runner_options, "file", lambda: self.root / "options.json"),
                                    (runner_options, "other_build", lambda *_: None),
                                    (runner_options, "memory_free", lambda: 64 << 30),
                                    (runner_options, "machine", lambda *_: dict(chip="Test", cores=8))):
            fixture = patch.object(target, name, value)
            fixture.start()
            self.addCleanup(fixture.stop)
        self.updates = []
        self.gate = threading.Event()
        self.entered = threading.Event()
        self.started = 0
        self.host = runner_host.Host(self.root, "127.0.0.1", self.updates.append, run=self.run_fixture)
        self.host.start()
        self.addCleanup(self.host.shutdown)
        self.addCleanup(self.gate.set)

    def run_fixture(self, job, source, output, parent, cancelled):
        self.started += 1
        self.entered.set()
        with tempfile.TemporaryDirectory(prefix="job-", dir=parent):
            while not self.gate.wait(0.05):
                if cancelled():
                    raise InterruptedError("Cancelled.")
            return 65, b"Expected failure"

    def pair(self):
        self.host.command("invite")
        invitation = wire.invited(self.updates[-1]["invitation"])
        with wire.connect(invitation) as sock:
            wire.send(sock, action="pair", name="Test Mac", secret=invitation["secret"])
            reply = network.response(sock)
        return dict(invitation, id=reply["id"], token=reply["token"])

    def invoke(self, peer):
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=MAC, size=3)
            self.assertTrue(network.response(sock)["ready"])
            sock.sendall(b"job")
            response = network.response(sock)
            self.assertEqual(wire.read(sock, response["log"]), b"Expected failure")
            return response["code"]

    def wait_for(self, predicate):
        for _ in range(100):
            if predicate():
                return
            time.sleep(0.05)
        self.fail("Timed out waiting for the host")

    def test_ios_requires_a_confirmed_environment_before_upload(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / PHONE["project"]).mkdir()
            for reply, engine in (({"ready": True}, None), ({"ready": True, "engine": "mac"}, "tart")):
                with patch.object(network.vm_run, "pack_source", side_effect=pack), patch.object(wire, "connect"), \
                        patch.object(wire, "send"), patch.object(network, "response", return_value=reply), \
                        patch.object(wire, "copy_out") as upload:
                    with self.assertRaisesRegex(ValueError, "No project sent"):
                        network.submit({"id": "client", "token": "fixture"}, PHONE, root, root, engine)
                    upload.assert_not_called()

    def test_native_host_takes_ios_and_still_refuses_a_vm(self):
        self.assertEqual(self.host.choose({"job": PHONE}), "mac")
        self.assertEqual(self.host.choose({"job": PHONE, "engine": "mac"}), "mac")
        peer = self.pair()
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=PHONE, engine="tart", size=3)
            with self.assertRaisesRegex(ValueError, "Tart VM"):
                network.response(sock)
        self.assertEqual(self.started, 0)

    def test_pair_once_pin_and_revoke(self):
        peer = self.pair()
        with self.assertRaisesRegex(ValueError, "identity"):
            with wire.connect(dict(peer, pin="a" * 64)):
                self.fail()
        with wire.connect(peer) as sock:
            wire.send(sock, action="pair", name="Test", secret=peer["secret"])
            with self.assertRaisesRegex(ValueError, "expired"):
                network.response(sock)
        self.assertNotIn(peer["token"], (self.root / "clients.json").read_text())
        self.host.command("revoke", peer["id"])
        with self.assertRaisesRegex(ValueError, "denied"):
            self.invoke(peer)
        self.assertEqual(self.started, 0)

    def test_a_removed_project_leaves_nothing_there_and_no_other_one_is_touched(self):
        mine, other = self.pair(), self.pair()
        one, two = "a" * 32, "b" * 32
        for peer, key in ((mine, one), (mine, two), (other, one)):
            (self.host.kept.place(peer["id"], key) / "file").write_text("x")
            with network.records.track(MAC, self.root, engine="mac", client=(peer["id"], "Test"), repository=key):
                pass
        def left():
            return sorted((data["sender"]["id"], data["repository"]) for path in network.records.directory().glob("*.json")
                          if (data := network.records.one(path)).get("sender"))
        def ask(**changes):
            with wire.connect(mine) as sock:
                wire.send(sock, action="remove", id=mine["id"], token=mine["token"], **changes)
                return network.response(sock)
        for bad in ("..", "a" * 31, None):
            with self.assertRaisesRegex(ValueError, "Invalid"):
                ask(repository=bad)
        run = self.host.active["x"] = runner_host.Run(mine["id"], False)
        run.project = self.host.owned(mine["id"], one)
        with self.assertRaisesRegex(ValueError, "Stop it first"):
            ask(repository=one)
        del self.host.active["x"]
        ask(repository=one)
        folder = self.host.kept.folder
        self.assertEqual([(folder / peer["id"] / key).exists() for peer, key in ((mine, one), (mine, two), (other, one))], [False, True, True])
        self.assertEqual(left(), sorted([(mine["id"], two), (other["id"], one)]))
        # From the sending side, with one more Mac that does not answer.
        for name, peer in (("mini", mine), ("away", dict(mine, port=9))):
            network.peers().mkdir(parents=True, exist_ok=True)
            wire.save(network.peers() / (name + ".json"), peer)
        with network.records.track(MAC, self.root, engine="mac", host="mini", repository=two) as record:
            with self.assertRaisesRegex(ValueError, "Stop it first"):
                network.remove(two)
        with contextlib.redirect_stdout(io.StringIO()) as said:
            network.remove(two)
        self.assertIn("copy on away could not", said.getvalue())
        self.assertFalse(record.file.exists() or (folder / mine["id"] / two).exists())

    def test_environment_option(self):
        command = ["test", "--project", MAC["project"], "--scheme", "Demo"]
        for flags, expected in (([], "chosen"), (["--environment", "mac"], "mac"), (["--environment", "tart"], "tart"), (["--engine", "tart"], "tart")):
            with patch.object(network, "local_test", return_value=0) as run, \
                    patch.object(network, "selected_engine", return_value="chosen"), \
                    patch.object(network.locations, "result_parent"):
                network.main(command + flags)
            self.assertEqual(run.call_args.args[3], expected)

    def test_received_test_is_recorded_with_its_sender(self):
        def run(*_, record, tart, overrides, **extra):
            self.assertFalse(tart)
            record.feed(b"Test Case '-[A b]' passed (0.100 seconds).\n")
            return 65, b"Expected failure"
        self.host.run, self.host.recorded = run, True
        earlier = set((self.root / "Runs").glob("*.json"))
        peer = self.pair()
        self.assertEqual(self.invoke(peer), 65)
        file, = set((self.root / "Runs").glob("*.json")) - earlier
        data = network.json.loads(file.read_text())
        self.assertEqual((data["sender"], data["code"], data["tests"][0]["name"], data["path"]),
                         (dict(id=peer["id"], name="Test Mac"), 65, "A/b", MAC["project"]))

    def test_progress_reaches_a_sender_that_asks(self):
        ready = threading.Event()
        def run(*args, record, tart, overrides, **extra):
            record.phase("Building")
            record.feed(b"SwiftCompile normal arm64 /a/B.swift (in target 'Demo' from project 'Demo')\n")
            while not ready.wait(0.05):
                args[4]()
            record.feed(b"Test Case '-[T.A b]' passed (0.100 seconds).\nTest Case '-[T.A c]' started.\n")
            time.sleep(1.1)
            args[4]()
            return 65, b"Test Case '-[T.A c]' failed (0.100 seconds).\n"
        self.host.run, self.host.recorded = run, True
        peer, seen = self.pair(), []
        merge = network.records.Record.merge
        def watch(record, update):
            merge(record, update)
            seen.append((record.data["phase"], record.data["now"], {k: v["state"] for k, v in record.tests.items()}))
            if update["now"]:
                ready.set()
        earlier = set((self.root / "Runs").glob("*.json"))
        with tempfile.TemporaryDirectory() as folder, patch.object(network.records.Record, "merge", watch), \
                patch.object(network.vm_run, "pack_source", side_effect=pack), \
                patch("sys.stdout"), patch("sys.stderr"):
            (Path(folder) / MAC["project"]).mkdir()
            self.assertEqual(network.submit(peer, MAC, Path(folder), Path(folder), alias="mini"), 65)
        self.assertIn(("Building", "Compiling Demo", {}), seen)
        self.assertEqual(seen[-1], ("Testing", "Compiling Demo", {"A/b": "passed", "A/c": "running"}))
        sent, = [data for file in set((self.root / "Runs").glob("*.json")) - earlier
                 if (data := network.json.loads(file.read_text()))["host"] == "mini"]
        self.assertEqual((sent["engine"], [item["state"] for item in sent["tests"]]), ("mac", ["passed", "failed"]))

    def test_a_pass_without_its_large_result_is_a_pass(self):
        self.host.run = lambda *_: (0, b"All passed")
        with tempfile.TemporaryDirectory() as folder, patch("sys.stdout"), patch("sys.stderr"), \
                patch.object(network.vm_run, "pack_source", side_effect=pack):
            (Path(folder) / MAC["project"]).mkdir()
            self.assertEqual(network.submit(self.pair(), MAC, Path(folder), Path(folder)), 0)

    def test_engine_mismatch_rejected_before_upload(self):
        peer = self.pair()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / MAC["project"]).mkdir()
            with patch.object(network.vm_run, "pack_source", side_effect=pack), \
                    patch.object(wire, "copy_out") as upload:
                with self.assertRaisesRegex(ValueError, "Tart VM is off"):
                    network.submit(peer, MAC, root, root, "tart")
                upload.assert_not_called()
        self.assertEqual(self.started, 0)

    def ask(self, peer, job=MAC, **extra):
        """The engine the host picks. The connection closes before anything is uploaded."""
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=job, size=3, **extra)
            engine = network.response(sock)["engine"]
        self.wait_for(lambda: not self.host.active)
        return engine

    def test_a_client_sees_only_its_own_picture(self):
        peer = self.pair()
        frame = self.root / "RUN.jpg"
        frame.write_bytes(b"picture")

        def ask(token=peer["token"], run=None):
            with wire.connect(peer) as sock:
                wire.send(sock, action="picture", id=peer["id"], token=token, run=run)
                return wire.read(sock, network.response(sock)["size"])
        def put(key):
            run = self.host.active[key + ":ONE"] = runner_host.Run(key, False)
            run.frame = frame
        put("another")
        self.assertEqual(ask(), b"")
        self.assertFalse(frame.with_suffix(".watch").exists())
        put(peer["id"])
        self.assertEqual((ask(), ask(run="ONE"), ask(run="TWO")), (b"picture", b"picture", b""))
        self.host.active.clear()
        self.assertTrue(frame.with_suffix(".watch").exists())
        with self.assertRaisesRegex(ValueError, "Access denied"):
            ask("wrong")

    def test_both_engines_share_one_pairing(self):
        peer = self.pair()
        self.assertEqual(self.ask(peer), "mac")
        with self.assertRaisesRegex(ValueError, "Tart VM is off"):
            self.ask(peer, engine="tart")
        with patch.object(jobs, "guest_image"):
            self.host.command("share", "mac,tart")
        self.assertEqual(self.updates[-1]["engines"], ["mac", "tart"])
        self.assertEqual([self.ask(peer), self.ask(peer, engine="mac"), self.ask(peer, engine="tart"), self.ask(peer, PHONE)],
                         ["tart", "mac", "tart", "tart"])
        self.assertEqual(self.ask(peer, PHONE, engine="mac"), "mac")
        for extra in (dict(engine="other"), dict(engine=["mac"])):
            with self.assertRaises(ValueError):
                self.ask(peer, **extra)
        self.host.command("share", "tart")
        with self.assertRaisesRegex(ValueError, "This Mac is off"):
            self.ask(peer, engine="mac")

    def test_turning_an_engine_off_stops_its_test(self):
        peer = self.pair()
        with patch.object(jobs, "guest_image"):
            self.host.command("share", "mac,tart")
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=MAC, size=1, engine="mac")
            self.assertTrue(network.response(sock)["ready"])
            sock.sendall(b"x")
            self.assertTrue(self.entered.wait(4))
            self.host.command("share", "tart")
            with self.assertRaisesRegex(ValueError, "Cancel"):
                network.response(sock)
        self.wait_for(lambda: not self.host.active)

    def test_missing_vm_leaves_this_mac_on(self):
        with patch.object(jobs, "guest_image", side_effect=ValueError("No template")):
            self.host.command("share", "mac,tart")
        self.assertEqual((self.updates[-1]["engines"], self.updates[-1]["problem"]), (["mac"], "No template"))

    def test_runs_go_side_by_side_up_to_the_limit(self):
        one, two = self.pair(), self.pair()
        runner_options.change({"runs": 2})
        with concurrent.futures.ThreadPoolExecutor() as executor:
            try:
                # Two from one Mac, and a third that waits.
                runs = [executor.submit(self.invoke, peer) for peer in (one, one)]
                self.wait_for(lambda: self.started == 2)
                runs.append(executor.submit(self.invoke, two))
                self.wait_for(lambda: [run.state for run in self.host.active.values()].count("Queued") == 1)
                self.assertEqual(next(client["state"] for client in self.updates[-1]["clients"] if client["id"] == one["id"]), "2 runs")
                time.sleep(0.5)
                self.assertEqual(self.started, 2)
                # The limit can be raised while they run.
                runner_options.change({"runs": 3})
                self.wait_for(lambda: self.started == 3)
            finally:
                self.gate.set()
            self.assertEqual([run.result() for run in runs], [65] * 3)
        self.assertEqual(list(self.host.sessions.iterdir()), [])

    def test_whose_turn_it_is(self):
        runner_options.change({"runs": 4})
        def add(name, *needs, project="p", queued=True):
            run = self.host.active[name] = runner_host.Run("a", False)
            run.project, run.needs, run.queued = project, set(needs), queued
            return run
        ui, app, plain, vm, other = add("1", "screen"), add("2", "screen"), add("3"), add("4", "vm"), add("5", project="q")
        # The first there goes first, and one that can't go yet holds up nothing.
        self.assertIn("before it", self.host.turn(plain))
        self.assertIsNone(self.host.turn(ui, 0))
        self.assertIn("the screen", self.host.turn(app))
        self.assertIn("memory", self.host.turn(plain, 5 << 30))
        self.assertIsNone(self.host.turn(plain))
        self.assertIsNone(self.host.turn(vm))
        self.assertIsNone(self.host.turn(other))
        self.assertIn("4 runs", self.host.turn(app))
        # Runs of one project build in different folders, and the first is the one kept warm.
        self.assertEqual([run.lane for run in (ui, plain, vm, other)], [0, 1, 2, 0])
        self.assertEqual(self.host.build("p", 0), "p")
        self.assertEqual(len(set(self.host.folders())), 4)
        ui.running, ui.queued = False, False
        self.assertIsNone(self.host.turn(app))
        self.assertEqual(app.lane, 0)
        # An open app takes nobody's place.
        app.state, app.record = runner_host.OPEN, type("Record", (), dict(data={"phase": "Open"}))()
        for run in (plain, vm, other):
            run.running = False
        runner_options.change({"runs": 1})
        self.assertIsNone(self.host.turn(plain, 0))
        self.host.check_open(plain)
        with self.assertRaisesRegex(ValueError, "needs the screen"):
            self.host.check_open(ui)
        self.host.active.clear()

    def test_ui_tests_are_told_from_the_scheme_and_plan(self):
        def target(name, kind):
            return f'X = {{ isa = PBXNativeTarget; name = {name}; productType = "com.apple.product-type.{kind}"; }};'
        project = target("AppTests", "bundle.unit-test") + target("AppUITests", "bundle.ui-testing")
        def scheme(*names, plan=None):
            plans = f'<TestPlans><TestPlanReference reference="container:{plan}.xctestplan" default="YES"/></TestPlans>' if plan else ""
            return ("<Scheme><TestAction>" + plans + "<Testables>" + "".join(
                f'<TestableReference skipped="{skipped}"><BuildableReference BlueprintName="{name}"/></TestableReference>' for name, skipped in names)
                + "</Testables></TestAction></Scheme>").encode()
        def plan(*names):
            return network.json.dumps({"testTargets": [{"target": {"name": name}, "enabled": on} for name, on in names]}).encode()
        folder = "Demo.xcodeproj/xcshareddata/xcschemes/Demo.xcscheme"
        def asks(files, **job):
            return jobs.uses_screen(dict(MAC, **job), archive({"Demo.xcodeproj/project.pbxproj": project.encode(), **files}))
        self.assertFalse(asks({folder: scheme(("AppTests", "NO"), ("AppUITests", "YES"))}))
        self.assertTrue(asks({folder: scheme(("AppTests", "NO"), ("AppUITests", "NO"))}))
        plans = {folder: scheme(plan="Unit"), "Unit.xctestplan": plan(("AppTests", True), ("AppUITests", False)), "All.xctestplan": plan(("AppUITests", True))}
        self.assertFalse(asks(plans))
        self.assertTrue(asks(plans, plan="All"))
        self.assertTrue(asks({}))
        self.assertTrue(asks({folder: b"<not xml"}))
        self.assertFalse(jobs.uses_screen(MAC, archive({"Demo.xcodeproj/project.pbxproj": target("AppTests", "bundle.unit-test").encode()})))
        self.assertFalse(asks({}, ios="iPhone 17"))

    def test_disconnect_cleans_up(self):
        peer = self.pair()
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=MAC, size=1)
            self.assertTrue(network.response(sock)["ready"])
            sock.sendall(b"x")
            self.assertTrue(self.entered.wait(4))
        self.wait_for(lambda: not self.host.active)
        self.assertEqual(list(self.host.sessions.iterdir()), [])

    def test_revoke_during_run_cancels(self):
        peer = self.pair()
        with concurrent.futures.ThreadPoolExecutor() as executor:
            f = executor.submit(self.invoke, peer)
            self.assertTrue(self.entered.wait(4))
            self.host.command("revoke", peer["id"])
            # A run that ends after that leaves nothing either.
            (self.host.kept.place(peer["id"], "one") / "data").write_text("x")
            with self.assertRaisesRegex(ValueError, "Cancel"):
                f.result(timeout=4)
        self.wait_for(lambda: not self.host.active)
        self.assertFalse((self.host.kept.folder / peer["id"]).exists())
        self.assertFalse(self.host.active)
        self.assertEqual(list(self.host.sessions.iterdir()), [])


class LocationTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.journal = self.root / "pending-folders.json"
        self.folder = self.root / "Custom folder"
        self.folder.mkdir()
        self.keep = self.folder / "job-important"
        self.keep.mkdir()

    def test_defaults_cover_ci_outputs(self):
        with jobs.locations.session(self.folder, {}, self.journal) as layout:
            env = jobs.environment(layout)
            args = jobs.xcode_arguments(MAC, layout)
            for key in ("HOME", "TMPDIR", "TMP", "TEMP", "XDG_CACHE_HOME", "CARGO_HOME",
                        "CLANG_MODULE_CACHE_PATH", "SWIFT_MODULECACHE_PATH",
                        "MBT_EXPORTS", "MBT_ARCHIVES"):
                self.assertTrue(Path(env[key]).is_relative_to(layout.root))
                self.assertTrue(Path(env[key]).is_dir())
            for key in ("SYMROOT", "OBJROOT", "DSTROOT", "CCHROOT", "CACHE_ROOT", "SDK_STAT_CACHE_DIR",
                        "MODULE_CACHE_DIR", "COMPILATION_CACHE_CAS_PATH", "INDEX_DATA_STORE_DIR",
                        "SHARED_PRECOMPS_DIR"):
                self.assertIn(f"{key}={layout.settings()[key]}", args)
                self.assertTrue(layout.settings()[key].is_relative_to(layout.root))
            for option in ("-derivedDataPath", "-packageCachePath", "-clonedSourcePackagesDirPath",
                           "-resultBundlePath"):
                self.assertTrue(Path(args[args.index(option) + 1]).is_relative_to(layout.root))
        self.assertEqual(list(self.folder.iterdir()), [self.keep])

    def test_same_parent_and_failure_cleanup(self):
        overrides = dict(derived=self.folder, packages=self.folder, modules=self.folder)
        with self.assertRaises(InterruptedError):
            with jobs.locations.session(self.root, overrides, self.journal) as layout:
                self.assertEqual(layout.modules.parent, layout.derived.parent)
                self.assertEqual(layout.packages.parent, layout.derived.parent)
                self.assertTrue(layout.products.is_relative_to(layout.derived))
                self.assertTrue(layout.intermediates.is_relative_to(layout.derived))
                self.assertEqual(len(wire.load(self.journal)), 2)
                (layout.root / "data").write_text("transient")
                raise InterruptedError("test")
        self.assertEqual(list(self.folder.iterdir()), [self.keep])
        self.assertEqual(list(self.root.iterdir()), [self.folder])

    def test_recovery_checks_identity_before_deleting(self):
        moved = self.root / "renamed"
        with self.assertRaisesRegex(ValueError, "changed"):
            with jobs.locations.session(self.folder, {}, self.journal) as layout:
                path = layout.root
                path.rename(moved)
                path.mkdir()
                (path / "mine").write_text("keep")
        self.assertTrue(self.journal.exists())
        self.assertEqual((path / "mine").read_text(), "keep")
        path.rename(self.root / "replacement")
        moved.rename(path)
        jobs.locations.cleanup(self.journal)
        self.assertFalse(self.journal.exists())
        self.assertFalse(path.exists())
        self.assertTrue(self.keep.exists())

    def test_missing_drive_and_failed_journal_never_fall_back(self):
        unavailable = self.root / "missing"
        with self.assertRaisesRegex(ValueError, "unavailable"):
            with jobs.locations.session(self.folder, {"cache": unavailable}, self.journal):
                self.fail()
        self.assertFalse(unavailable.exists())
        with patch.object(wire, "save", side_effect=OSError("full")), self.assertRaises(OSError):
            with jobs.locations.session(self.folder, {}, self.journal):
                self.fail()
        self.assertEqual(list(self.folder.iterdir()), [self.keep])

    def test_cli_settings_persist_and_results_override(self):
        config = self.root / "private"
        with patch.object(wire, "BASE", config), contextlib.redirect_stdout(io.StringIO()):
            network.main(["locations", "--derived", str(self.folder), "--results", str(self.folder)])
            self.assertEqual(jobs.locations.host_settings(config / "Host"), dict(derived=self.folder))
            self.assertEqual(jobs.locations.result_parent(config, None), self.folder)
            self.assertEqual(jobs.locations.result_parent(config, self.keep), self.keep)
            with self.assertRaises(ValueError):
                network.main(["locations", "--xcode", str(self.folder)])
            network.main(["locations", "--derived", "default"])
            self.assertEqual(jobs.locations.read(config), {"results": str(self.folder)})
            network.main(["locations", "--reset"])
            self.assertEqual(jobs.locations.read(config), {})
        self.assertEqual(list(self.folder.iterdir()), [self.keep])

    def test_removed_locations_keep_required_paths_private_and_skip_optional_folders(self):
        base = self.root / "private"
        with patch.object(wire, "BASE", base), contextlib.redirect_stdout(io.StringIO()):
            network.main(["locations", "--derived", str(self.folder)])
            network.main(["locations", "--derived", "removed", "--sessions", "removed",
                          "--home", "removed", "--temp", "removed", "--results", "removed",
                          "--archives", "removed", "--exports", "removed", "--xcode", "removed"])
            settings = jobs.locations.host_settings(base / "Local")
            self.assertEqual(settings, {"archives": None, "exports": None})
            self.assertEqual(jobs.locations.result_parent(base, None), Path.home() / "Library/Developer/MacBuildTools/Results")
            with jobs.locations.session(self.root, settings, self.journal) as layout:
                env = jobs.environment(layout)
                for key in ("HOME", "TMPDIR"):
                    self.assertTrue(Path(env[key]).is_relative_to(layout.root))
                self.assertTrue(layout.derived.is_relative_to(layout.root))
                for key in ("MBT_ARCHIVES", "MBT_EXPORTS"):
                    self.assertNotIn(key, env)
                    self.assertNotIn(key, layout.settings())
                self.assertFalse((layout.root / "Archives").exists())
                self.assertFalse((layout.root / "Exports").exists())
            self.assertFalse(layout.root.exists())
            self.assertTrue(self.keep.exists())
            network.main(["locations", "--archives", "default", "--exports", "default"])
            self.assertEqual(jobs.locations.host_settings(base / "Local"), {})
            network.main(["locations", "--reset"])
            self.assertEqual(jobs.locations.read(base), {})

    def test_no_remote_path_overrides(self):
        for key in jobs.locations.KEYS:
            with self.assertRaises(ValueError):
                jobs.validate(dict(MAC, **{key: str(self.keep)}))

    @unittest.skipUnless(os.environ.get("MBT_TEST_XCODE_PATHS"), "Requires full Xcode")
    def test_xcode_resolves_build_settings_for_both_storage_modes(self):
        base = Path(__file__).resolve().parents[1]
        job = dict(MAC, project="Examples/Probe/DesktopProbe.xcodeproj", scheme="DesktopProbe")
        for overrides in ({}, dict(derived=self.folder, products=self.folder, cache=self.folder,
                                    modules=self.folder, staging=self.folder, intermediates=self.folder)):
            with jobs.locations.session(self.root, overrides, self.journal) as layout:
                args = jobs.xcode_arguments(job, layout)
                args.remove("test")
                i = args.index("-resultBundlePath")
                del args[i:i+2]
                raw = sp.check_output(args + ["-showBuildSettings", "-json"], cwd=base,
                                      env=jobs.environment(layout), timeout=90, stderr=sp.PIPE)
                settings = json.loads(raw)[0]["buildSettings"]
                for key, path in layout.settings().items():
                    self.assertEqual(settings[key], str(path), key)
                for key in ("BUILD_DIR", "BUILD_ROOT", "BUILT_PRODUCTS_DIR", "CONFIGURATION_BUILD_DIR",
                            "CONFIGURATION_TEMP_DIR", "DERIVED_FILES_DIR", "DERIVED_SOURCES_DIR",
                            "DWARF_DSYM_FOLDER_PATH", "INSTALL_ROOT", "OBJECT_FILE_DIR", "PROJECT_TEMP_DIR",
                            "PROJECT_TEMP_ROOT", "SDK_STAT_CACHE_PATH", "TARGET_BUILD_DIR", "TARGET_TEMP_DIR",
                            "TEMP_DIR", "TEMP_FILES_DIR", "TEMP_ROOT", "TEMP_SANDBOX_DIR", "UNINSTALLED_PRODUCTS_DIR"):
                    path = Path(settings[key])
                    self.assertTrue(path.is_relative_to(layout.root) or
                                    (overrides and path.is_relative_to(layout.derived.parent)), key)
