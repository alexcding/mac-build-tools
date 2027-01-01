"""Run records use sample logs and a private folder. No Xcode, VM or real settings."""
import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from Scripts import network
import runner_jobs as jobs
import runner_records as records
import runner_wire as wire

JOB = dict(project="App/Demo.xcodeproj", scheme="Demo", plan="", ios="", os="")
LOG = b"""Building
Test Case '-[DemoTests.NoteTests testAdds]' started.
Test Case '-[DemoTests.NoteTests testAdds]' passed (0.250 seconds).
Test Case '-[DemoTests.NoteTests testSaves]' started.
/src/NoteTests.swift:12: error: -[DemoTests.NoteTests testSaves] : XCTAssertEqual failed: ("a") is not equal to ("b")
Test Case '-[DemoTests.NoteTests testSaves]' failed (1.500 seconds).
Test case 'SyncTests/testBadge()' passed on 'My Mac - Demo (123)' (0.012 seconds)
\xe2\x97\x87 Test run started.
\xe2\x97\x87 Test parses() started.
\xe2\x9c\x98 Test parses() recorded an issue at ParseTests.swift:3:5: Expectation failed: x == 1
\xe2\x9c\x98 Test parses() failed after 0.003 seconds with 1 issue.
\xe2\x9c\x94 Test "Reads a file" passed after 0.001 seconds.
\xe2\x9c\x98 Test run with 2 tests in 0 suites failed after 0.004 seconds with 1 issue.
"""


class RecordTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        base = patch.object(wire, "BASE", self.root / "private")
        base.start()
        self.addCleanup(base.stop)

    def saved(self):
        file, = records.directory().glob("*.json")
        self.assertEqual(file.stat().st_mode & 0o077, 0)
        return json.loads(file.read_text())

    def test_reads_every_test_format_in_pieces(self):
        with records.track(JOB, self.root, engine="mac") as record:
            for index in range(0, len(LOG), 7):
                record.feed(LOG[index:index + 7])
            self.assertEqual(self.saved()["phase"], "Testing")
            record.finish(65, result=self.root / "Tests.xcresult")
        data = self.saved()
        tests = {item["name"]: item for item in data["tests"]}
        self.assertEqual({name: item["state"] for name, item in tests.items()}, {
            "NoteTests/testAdds": "passed", "NoteTests/testSaves": "failed", "SyncTests/testBadge()": "passed",
            "parses()": "failed", "Reads a file": "passed"})
        self.assertIn("XCTAssertEqual", tests["NoteTests/testSaves"]["message"])
        self.assertTrue(tests["NoteTests/testSaves"]["message"].endswith('to ("b") (NoteTests.swift:12)'))
        self.assertEqual(records.shorter("x" * 400 + " (NoteTests.swift:12)"), "x" * 279 + " (NoteTests.swift:12)")
        self.assertIn("ParseTests.swift:3:5", tests["parses()"]["message"])
        self.assertEqual(tests["NoteTests/testSaves"]["seconds"], 1.5)
        self.assertEqual((data["project"], data["code"], data["branch"]), ("Demo", 65, self.root.name))

    def test_stop_and_failure_are_recorded(self):
        with self.assertRaises(KeyboardInterrupt), records.track(JOB, self.root, engine="tart") as record:
            record.feed(b"Test Case '-[A b]' started.\n")
            raise KeyboardInterrupt
        data = self.saved()
        self.assertTrue(data["stopped"])
        self.assertEqual(data["tests"][0]["state"], "skipped")
        records.directory().joinpath(data["id"] + ".json").unlink()
        with self.assertRaises(ValueError), records.track(JOB, self.root, engine="tart"):
            raise ValueError("No template")
        self.assertEqual(self.saved()["problem"], "No template")

    def test_unwritable_records_do_not_change_a_test(self):
        with patch.object(wire, "save", side_effect=OSError("full")), records.track(JOB, self.root, engine="mac") as record:
            record.feed(LOG)
            record.finish(0)

    def test_old_records_are_removed(self):
        with patch.object(records, "KEEP", 3):
            for _ in range(5):
                with records.track(JOB, self.root, engine="mac") as record:
                    record.finish(0)
            records.prune()
        self.assertEqual(len(list(records.directory().glob("*.json"))), 3)

    def test_each_phase_is_noted_once_with_its_start(self):
        with records.track(JOB, self.root, engine="mac") as record:
            record.phase("Building")
            record.feed(b"CompileC a (in target 'A' from project 'B')\n")
            record.phase("Open")
            steps = records.one(record.file)["steps"]
            self.assertEqual([step["name"] for step in steps], ["Copying", "Building", "Open"])
            self.assertEqual(steps, sorted(steps, key=lambda step: step["at"]))
            record.finish(0)
        self.assertEqual(records.one(record.file)["steps"][-1]["name"], "Finished")

    def test_child_output_is_followed_and_returned_whole(self):
        (self.root / "project").mkdir()
        seen = []
        code, log = jobs.run_child(["/bin/sh", "-c", "echo one; sleep 0.5; echo two"], self.root, {}, lambda: False,
                                   watch=lambda data: data and seen.append(data))
        self.assertEqual((code, log), (0, b"one\ntwo\n"))
        self.assertEqual(seen, [b"one\n", b"two\n"])

    def test_swift_tests_with_arguments_and_known_issues(self):
        # Copied from Swift Testing's own output.
        lines = """\u25c7 Test good(x:) started.
\u25c7 Test case passing 1 argument x \u2192 1 to good(x:) started.
\u2714 Test good(x:) with 3 test cases passed after 0.001 seconds.
\u25c7 Test "Named one" started.
\u2718 Test "Named one" recorded an issue with 2 arguments x \u2192 2, y \u2192 3 at P.swift:4:73: Expectation failed: x == 1
\u2718 Test "Named one" with 2 test cases failed after 0.001 seconds with 1 issue.
\u25c7 Test known() started.
\u2718 Test known() recorded a known issue at P.swift:5:39: Expectation failed: 1 == 2
\u2714 Test known() passed after 0.001 seconds with 1 known issue.
"""
        with records.track(JOB, self.root, engine="mac") as record:
            record.feed(lines.encode())
            record.finish(65)
        tests = {item["name"]: item for item in self.saved()["tests"]}
        self.assertEqual({name: item["state"] for name, item in tests.items()},
                         {"good(x:)": "passed", "Named one": "failed", "known()": "passed"})
        self.assertEqual(tests["Named one"]["message"], "Expectation failed: x == 1 (P.swift:4:73)")

    def test_build_steps_are_short_and_progress_is_checked(self):
        for line, expected in [
            ("SwiftCompile normal arm64 Compiling\\ A.swift /x/A.swift (in target 'App' from project 'P')", "Compiling App"),
            ("PhaseScriptExecution Build\\ Rust\\ backend /x/Script-1.sh (in target 'App' from project 'P')", "Running script Build Rust backend"),
            ("   Compiling serde v1.0.2", "Compiling serde v1.0.2"),
            ("    cd /private/project", None), ("note: words", None)]:
            self.assertEqual(records.activity(line), expected)
        with records.track(JOB, self.root, engine="mac", host="mini") as record:
            for index in range(400):
                record.feed(f"Test Case '-[A test{'x' * 80}{index}]' passed (0.100 seconds).\n".encode())
            total = 0
            while tests := (update := record.progress())["tests"]:
                self.assertLess(len(json.dumps(update)), wire.HEADER)
                total += len(tests)
            self.assertEqual(total, 400)
            for bad in (None, {}, dict(phase="Testing", now="", tests=[dict(name="A", state="won")])):
                with self.assertRaises(ValueError):
                    record.merge(bad)
            record.merge(dict(phase="Build\x1b[31ming", now="", tests=[]))
            self.assertNotIn("\x1b", record.data["phase"])
            record.finish(0)

    def test_a_quiet_build_still_says_it_is_going(self):
        clock = [100.0]
        with patch.object(records.time, "monotonic", lambda: clock[0]), patch("builtins.print") as say:
            with records.track(JOB, self.root, engine="mac", echo=True) as record:
                record.phase("Building")
                for _ in range(65):
                    clock[0] += 1
                    record.feed(b"")
                record.finish(0)
        self.assertEqual([call.args[1] for call in say.call_args_list], ["Building"] * 3)

    def test_endless_output_is_stopped(self):
        (self.root / "project").mkdir()
        slow = lambda data: time.sleep(0.05)
        with patch.object(jobs, "MAX_LOG", 3 << 20), self.assertRaisesRegex(ValueError, "exceeded"):
            jobs.run_child(["/usr/bin/yes"], self.root, {}, lambda: False, limit=20, watch=slow)
        start = time.monotonic()
        with patch.object(jobs, "MAX_LOG", 1 << 40), self.assertRaises(InterruptedError):
            jobs.run_child(["/usr/bin/yes"], self.root, {}, lambda: time.monotonic() - start > 0.3, limit=20, watch=slow)

    def test_waiting_for_the_vm_ends(self):
        import vm_probe
        with records.track(JOB, self.root, engine="tart") as record, patch.object(jobs.time, "sleep"), \
                patch("sys.stderr"):
            with patch.object(vm_probe, "vm_free", side_effect=[False, False, True]):
                jobs.wait_for_vm(lambda: False, record)
            self.assertEqual(self.saved()["phase"], "Waiting")
            with patch.object(vm_probe, "vm_free", return_value=False):
                with self.assertRaises(InterruptedError):
                    jobs.wait_for_vm(lambda: True, record)
                with self.assertRaisesRegex(ValueError, "in use"):
                    jobs.wait_for_vm(lambda: False, record, limit=0.01)
            record.finish(0)

    def test_screen_is_copied_only_while_watched(self):
        import guest_ui
        stop, frame = threading.Event(), self.root / "run.jpg"
        with patch.object(guest_ui, "prepare") as prepare, \
                patch.object(guest_ui, "perform", return_value=(b"image", False)) as perform, \
                patch.object(stop, "wait", side_effect=[False, False, False, True]):
            watch = frame.with_suffix(".watch")
            watch.touch()
            os.utime(watch, (time.time() - 60,) * 2)
            perform.side_effect = lambda *_: (b"image", False)
            records.mirror("vm", frame, stop)
            prepare.assert_not_called()
            perform.assert_not_called()
        with patch.object(guest_ui, "prepare") as prepare, \
                patch.object(guest_ui, "perform", return_value=(b"image", False)), \
                patch.object(stop, "wait", side_effect=[False, False, True]):
            watch.touch()
            records.mirror("vm", frame, stop)
            prepare.assert_called_once_with("vm")
        self.assertEqual(frame.read_bytes(), b"image")

    def test_local_run_leaves_a_record(self):
        def run(job, source, output, *_, record, **options):
            record.phase("Building")
            record.feed(LOG)
            return 65, b"log"
        with patch.object(network.vm_run, "pack_source"), patch.object(jobs, "run_job", run), \
                patch("sys.stdout"):
            self.assertEqual(network.local_test(JOB, self.root, self.root, "mac"), 65)
        self.assertEqual(self.saved()["code"], 65)


if __name__ == "__main__":
    unittest.main()
