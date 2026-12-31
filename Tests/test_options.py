"""Roles, settings and repository copies between two ends on this Mac. No Xcode and no real runner data."""
import json
from pathlib import Path
import shutil
import subprocess as sp
import tempfile
import time
import unittest
from unittest.mock import patch

from Scripts import network
import runner_mirror as mirror
import runner_options as options
import runner_wire as wire
import test_network
from test_network import MAC


class OptionsTests(unittest.TestCase):
    setUpClass = classmethod(test_network.NetworkTests.setUpClass.__func__)
    tearDownClass = classmethod(test_network.NetworkTests.tearDownClass.__func__)
    setUp, pair, invoke = (getattr(test_network.NetworkTests, name) for name in ("setUp", "pair", "invoke"))
    run_fixture, wait_for = test_network.NetworkTests.run_fixture, test_network.NetworkTests.wait_for

    def tearDown(self):
        (self.root / "options.json").unlink(missing_ok=True)
        self.host.kept.clear()

    def give(self, peer, role):
        self.host.command("role", f"{peer['id']}:{role}")

    def test_roles(self):
        peer = self.pair()
        self.assertEqual(network.manage(peer)["role"], "tester")
        with self.assertRaisesRegex(ValueError, "is a tester there and cannot change settings"):
            network.manage(peer, {"jobs": 4})
        with self.assertRaisesRegex(ValueError, "cannot change settings"):
            network.manage(peer, clear=True)
        self.give(peer, "viewer")
        self.assertNotIn("changes", network.manage(peer))
        with self.assertRaisesRegex(ValueError, "cannot run tests"):
            self.invoke(peer)
        self.assertEqual(self.started, 0)
        self.give(peer, "admin")
        self.assertEqual(network.manage(peer, {"jobs": 4, "cache": False})["options"]["jobs"], 4)
        self.assertEqual(options.read()["cache"], False)
        self.assertEqual(network.manage(peer)["changes"][0], dict(network.manage(peer)["changes"][0], who="Test Mac", what="jobs = 4, cache = off"))
        with self.assertRaisesRegex(ValueError, "denied"):
            network.manage(dict(peer, token="0" * 64))

    def test_no_one_can_promote_themselves(self):
        peer = self.pair()
        self.give(peer, "admin")
        for changes in ({"role": "admin"}, {"remoteChanges": True}, {"mac": True}):
            with self.assertRaisesRegex(ValueError, "Unknown option"):
                network.manage(peer, changes)
        self.host.clients[peer["id"]]["role"] = "owner"
        with self.assertRaisesRegex(ValueError, "viewer"):
            network.manage(peer, {"jobs": 4})

    def test_macs_paired_before_roles_can_still_test(self):
        peer = self.pair()
        del self.host.clients[peer["id"]]["role"]
        self.gate.set()
        self.assertEqual(self.invoke(peer), 65)

    def test_a_viewer_loses_a_running_test(self):
        peer = self.pair()
        with wire.connect(peer) as sock:
            wire.send(sock, action="test", id=peer["id"], token=peer["token"], job=MAC, size=3)
            network.response(sock)
            sock.sendall(b"job")
            self.assertTrue(self.entered.wait(5))
            # The state can be read while a test runs.
            self.assertEqual(network.manage(peer)["active"], [dict(state="Testing", engine="mac", yours=True)])
            self.give(peer, "viewer")
            with self.assertRaisesRegex(ValueError, "Cancelled"):
                network.response(sock)

    def test_a_bad_change_changes_nothing(self):
        peer = self.pair()
        self.give(peer, "admin")
        for bad in ({"jobs": 0}, {"jobs": True}, {"jobs": "4"}, {"cache": 1}, {"display": "off"}, {"tart": "yes"}, ["jobs"]):
            with self.assertRaises(ValueError):
                network.manage(peer, dict({"storageGB": 9}, **bad) if isinstance(bad, dict) else bad)
        self.assertEqual(options.read()["storageGB"], 20)

    def test_a_damaged_file_keeps_defaults(self):
        for text in ("{", "[]", '{"jobs": 900, "other": 1, "cache": false}'):
            (self.root / "options.json").write_text(text)
            self.assertEqual(options.read()["jobs"], options.OPTIONS["jobs"][0])
        self.assertFalse(options.read()["cache"])

    def test_tart_and_display(self):
        peer = self.pair()
        self.give(peer, "admin")
        with patch.object(network.jobs, "guest_image"):
            self.assertEqual(network.manage(peer, {"tart": True})["environments"], ["mac", "tart"])
        self.assertTrue(any(update.get("applied") for update in self.updates))
        self.assertEqual(network.manage(peer, {"tart": False})["environments"], ["mac"])
        self.assertEqual(network.manage(peer, {"display": "computer"})["app"]["display"], "computer")
        self.assertTrue(any(update.get("display") == "computer" for update in self.updates))
        self.host.engines = {"tart"}
        with self.assertRaisesRegex(ValueError, "only one"):
            network.manage(peer, {"tart": False})

    def test_an_admin_updates_it_from_another_mac(self):
        peer = self.pair()
        with self.assertRaisesRegex(ValueError, "cannot change settings"):
            network.manage(peer, {"update": True})
        self.give(peer, "admin")
        with self.assertRaisesRegex(ValueError, "itself there"):
            network.manage(peer, {"update": True})
        with self.assertRaisesRegex(ValueError, "Update it there once"):
            network.update(peer, "mini")
        self.host.command("app", '{"version": "0.3.5", "updates": "on"}')
        with self.assertRaisesRegex(ValueError, "Choose on"):
            network.manage(peer, {"update": False})
        network.manage(peer, {"update": True})
        self.assertTrue(any(update.get("update") for update in self.updates))
        self.assertEqual(network.manage(peer)["changes"][0]["what"], "Asked for the newest version")
        # It waits for a run, restarts, and is back with another version.
        ask, steps = network.manage, iter([dict(version="0.3.5", updates="Waiting to install 0.3.6"), None, {}, dict(version="0.3.6", updates="on")])

        def look(peer, changes=None):
            if changes:
                return ask(peer, changes)
            if look.first:
                look.first = False
                return ask(peer)
            if (app := next(steps)) is None:
                raise ConnectionRefusedError
            return {"app": app}
        look.first = True
        with patch.object(network, "manage", look), patch.object(network.time, "sleep"):
            self.assertEqual(network.update(peer, "mini"), 0)
        self.assertIsNone(next(steps, None))

    def test_command_line_values(self):
        self.assertEqual(options.parse(["jobs=4", "cache=off", "wait=on", "display=dim"]),
                         dict(jobs=4, cache=False, wait=True, display="dim"))

    def test_waiting_for_a_build(self):
        names = iter(["xcodebuild", "xcodebuild", None])
        phases = []
        record = type("Record", (), dict(data={}, phase=lambda self, name: phases.append((name, self.data["now"]))))()
        with patch.object(options, "other_build", lambda *_: next(names)), patch.object(options.time, "sleep"), \
                patch.object(options.time, "monotonic", side_effect=range(0, 1000, 3)):
            options.wait_for_builds(lambda: False, record)
        self.assertEqual(phases, [("Waiting for another build", "xcodebuild is running on this Mac")] * 2)
        with patch.object(options, "other_build", lambda *_: "xcodebuild"), self.assertRaises(InterruptedError):
            options.wait_for_builds(lambda: True)

    # Repository copies

    def checkout(self, files):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name).resolve()
        sp.run(["/usr/bin/git", "init", "-q"], cwd=root, check=True)
        self.write(root, dict({"Demo.xcodeproj/project.pbxproj": "data"}, **files))
        return root

    def write(self, root, files):
        for name, text in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text)

    def test_only_changes_are_sent_and_the_run_gets_everything(self):
        seen, sent = [], []
        def run(job, source, output, parent, cancelled):
            with tempfile.TemporaryDirectory(dir=parent) as folder:
                network.jobs.unpack(source, Path(folder))
                seen.append({str(path.relative_to(folder)): path.read_text() for path in Path(folder).rglob("*") if path.is_file()})
            return 65, b""
        self.host.run = run
        peer, root = self.pair(), self.checkout({"a.txt": "one", "b/c.txt": "two" * 5000, "gone.txt": "x"})
        difference = mirror.difference
        def watch(stream, names, output):
            sent.append(sorted(names))
            difference(stream, names, output)
        def test():
            with patch("sys.stdout"), patch("sys.stderr"), patch.object(mirror, "difference", watch):
                network.submit(peer, MAC, root, root)
        with patch("sys.stdout"), patch("sys.stderr"):
            network.send_copy(peer, root)
        test()
        self.assertEqual(sent, [])
        self.write(root, {"a.txt": "changed", "new file.txt": "new"})
        (root / "gone.txt").unlink()
        test()
        self.assertEqual(sent, [["a.txt", "new file.txt"]])
        self.assertEqual(seen[-1], {"Demo.xcodeproj/project.pbxproj": "data", "a.txt": "changed", "b/c.txt": "two" * 5000, "new file.txt": "new"})
        self.assertEqual(network.manage(peer)["storage"]["projects"], 1)
        # Without the copy, or with one that is damaged, the run still gets the whole project.
        self.host.kept.clear()
        test()
        self.assertEqual((len(sent), seen[-1]), (1, seen[-2]))
        # Packing may take longer than the host waits for a message.
        self.write(root, {"a.txt": "slow"})
        slow = []
        def late(stream, names, output):
            slow.append(names)
            time.sleep(11)
            difference(stream, names, output)
        with patch("sys.stdout"), patch("sys.stderr"), patch.object(mirror, "difference", late):
            network.submit(peer, MAC, root, root)
        self.assertEqual((len(slow), seen[-1]["a.txt"]), (1, "slow"))
        copy, = self.host.kept.folder.glob("*/*/copy.tar.gz")
        copy.write_bytes(b"\0" * copy.stat().st_size)
        with self.assertRaises(ValueError):
            test()
        self.host.kept.clear()
        options.change({"mirror": False})
        test()
        self.assertEqual(seen[-1], seen[-2])

    def test_worktrees_share_one_copy_and_other_macs_do_not(self):
        root = self.checkout({})
        sp.run(["/usr/bin/git", "-c", "user.name=a", "-c", "user.email=a", "commit", "-q", "--allow-empty", "-m", "a"], cwd=root, check=True)
        tree = root / "tree"
        sp.run(["/usr/bin/git", "worktree", "add", "-q", tree], cwd=root, check=True, capture_output=True)
        self.assertEqual(mirror.repository(root), mirror.repository(tree))
        first, second = self.host.kept.place("a", "0" * 32), self.host.kept.place("b", "0" * 32)
        self.assertNotEqual(first, second)
        for bad in ("../x", "", None, "A" * 32):
            with self.assertRaises(ValueError):
                mirror.valid_key(bad)

    def test_oldest_is_removed_over_the_limit(self):
        for number, name in enumerate(("1", "2")):
            folder = self.host.kept.place("a", name * 32)
            (folder / "data").write_bytes(b"x" * 200000)
            for path in (folder / "data", folder):
                network.os.utime(path, (number + 1000, number + 1000))
        self.host.kept.prune(300000)
        self.assertEqual([path.name for path in self.host.kept.folder.glob("*/*")], ["2" * 32])
