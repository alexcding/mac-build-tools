import base64
import json
import os
from pathlib import Path
import select
import subprocess as sp
import tempfile
import unittest
from unittest.mock import patch

from Scripts import guest_ui, vm_agent


class GuestUITests(unittest.TestCase):
    def setUp(self):
        self.vm = vm_agent.Desktop(Path("/project"), Path("/library/readonly.nosync"), False)
        self.addCleanup(self.vm.discard)

    def test_bad_actions_and_stale_coordinates_do_not_start_a_desktop(self):
        with patch.object(self.vm, "start") as start, patch.object(sp, "run") as run:
            for name, args in [
                ("desktop_click", {"x": 0, "y": 0}),
                ("desktop_click", {"x": 1440, "y": 0}),
                ("desktop_click", {"x": 1, "y": True}),
                ("desktop_click", {"x": 1, "y": 0, "button": "third"}),
                ("desktop_scroll", {"x": 12, "y": 23, "delta": -5001}),
                ("desktop_drag", {"x": 2, "y": 2, "endY": 0}),
                ("desktop_type", {"text": "a" * 8193}),
                ("desktop_type", {"text": "a" * 1025, "mode": "keys"}),
                ("desktop_type", {"text": "Hi", "mode": "unknown"}),
                ("desktop_screenshot", {"image": "/host"}),
                ("desktop_key", {"key": "return", "template": "/other"}),
            ]:
                with self.subTest(name=name), self.assertRaises(ValueError):
                    self.vm.call(name, args)
            start.assert_not_called()
            run.assert_not_called()

    def test_capture_and_input_only_use_the_session_and_never_the_host_clipboard(self):
        self.vm.name = "private"
        data = b"\xff\xd8\xffimage\xff\xd9"
        typed = "not a shell expansion: $(hostname) · 中文"
        with patch.object(sp, "run") as command, patch.object(guest_ui, "bounded", command):
            command.return_value = sp.CompletedProcess([], 0, data)
            reply = vm_agent.response(self.vm, {"id": 1, "method": "tools/call",
                                                "params": {"name": "desktop_screenshot"}})
            result = reply["result"]["content"][0]
            self.assertEqual(result["mimeType"], "image/jpeg")
            self.assertEqual(base64.b64decode(result["data"]), data)
            self.assertTrue(self.vm.ui_ready)
            expires = self.vm.expires
            self.vm.call("desktop_status", {})
            self.assertEqual(self.vm.expires, expires)
            command.return_value = sp.CompletedProcess([], 0, b"OK\n")
            self.assertEqual(self.vm.call("desktop_type", {"text": typed}), ("OK", False))
            self.assertEqual(command.call_count, 3)  # one compile and two guest calls
            for call in command.call_args_list:
                self.assertEqual(call.args[0][:4], ["tart", "exec", "-i", "private"])
                self.assertNotIn(typed, call.args[0])
            self.assertEqual(json.loads(command.call_args.args[1]),
                             {"action": "desktop_type", "text": typed})
            self.assertIn("kern.hv_vmm_present", command.call_args_list[0].args[0][6])
            self.assertIn(b"CGPreflightPostEventAccess()", command.call_args_list[0].kwargs["input"])
        self.vm.discard()
        self.assertFalse(self.vm.ui_ready)
        self.assertIsNone(self.vm.expires)
        with self.assertRaises(ValueError):
            self.vm.call("desktop_key", {"key": "cmd+a"})

    def test_transport_errors_do_not_become_images(self):
        for code, data in [(0, b"OK"), (0, b"\xff\xd8\xffmissing end"), (1, b"No guest permission")]:
            with patch.object(guest_ui, "bounded", return_value=sp.CompletedProcess([], code, data)):
                result, failed = guest_ui.perform("vm", "desktop_screenshot", {})
                self.assertTrue(failed)
                self.assertIsInstance(result, str)

    def test_guest_output_is_never_held_past_its_limit(self):
        result = guest_ui.bounded(["/usr/bin/yes"], b"", limit=1000, timeout=20)
        self.assertEqual(len(result.stdout), 1001)
        self.assertEqual(guest_ui.bounded(["/bin/cat"], b"typed", limit=1000, timeout=20).stdout, b"typed")
        with self.assertRaises(sp.TimeoutExpired):
            guest_ui.bounded(["/bin/sleep", "20"], b"", limit=1000, timeout=0.2)

    def test_nested_guest_tools_validate_coordinates_and_nonempty_text(self):
        for action, args in [
            ("desktop_click", dict(x=0, y=899, button="double")),
            ("desktop_drag", dict(x=50, y=30, endX=1439, endY=50)),
            ("desktop_scroll", dict(x=100, y=100, delta=-200)),
            ("desktop_key", dict(key="cmd+shift+g")),
            ("desktop_type", dict(text="hello")),
            ("desktop_type", dict(text="a" * 8192, mode="paste")),
        ]:
            guest_ui.validate(action, args)


@unittest.skipUnless(os.environ.get("TESTRELAY_TEST_VM_CLI"), "Requires a prepared disposable Mac")
class LiveDesktopTests(unittest.TestCase):
    def test_mcp_controls_a_real_window_only_in_the_guest(self):
        cli = Path(os.environ["TESTRELAY_TEST_VM_CLI"])
        self.assertTrue(cli.is_absolute() and cli.is_file())
        repo = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as root:
            sp.run(["/usr/bin/git", "init", "-q"], cwd=root, check=True)
            for file in ["Examples/Probe/App/Probe.swift", "Tests/GuestForm.swift"]:
                (Path(root) / Path(file).name).write_bytes((repo / file).read_bytes())
            process = sp.Popen([cli, "vm", "agent", "--root", root], stdin=sp.PIPE, stdout=sp.PIPE)
            self.request_id = 0

            def send(method, params):
                self.request_id += 1
                message = dict(jsonrpc="2.0", id=self.request_id, method=method, params=params)
                process.stdin.write(json.dumps(message).encode() + b"\n")
                process.stdin.flush()
                self.assertTrue(select.select([process.stdout], [], [], 900)[0], method)
                reply = json.loads(process.stdout.readline())
                self.assertEqual(reply["id"], self.request_id)
                return reply["result"]

            def call(name, **args):
                response = send("tools/call", dict(name=name, arguments=args))
                self.assertFalse(response["isError"], str(response)[:400])
                return response["content"][0]

            def shell(script):
                return call("desktop_run", argv=["/bin/sh", "-ec", script])["text"].split("\n", 1)[1]

            try:
                send("initialize", dict(protocolVersion="2025-06-18", capabilities={},
                                        clientInfo=dict(name="test", version="1")))
                self.assertFalse(json.loads(call("desktop_status")["text"])["active"])
                field, button = json.loads(shell("""
                    test "$TESTRELAY_VM" = 1
                    /usr/bin/swiftc -parse-as-library -D TESTRELAY_UNIT_TESTS Probe.swift GuestForm.swift -o Form
                    /usr/bin/nohup ./Form >form.log 2>&1 </dev/null &
                    for i in $(seq 1 120); do
                        if test -s points.json; then cat points.json; exit; fi
                        sleep 0.1
                    done
                    cat form.log
                    exit 1
                """))
                image = call("desktop_screenshot")
                self.assertEqual(image["mimeType"], "image/jpeg")
                self.assertTrue(base64.b64decode(image["data"]).startswith(b"\xff\xd8\xff"))
                call("desktop_click", x=field[0], y=field[1])
                call("desktop_drag", x=field[0] - 170, y=field[1], endX=field[0], endY=field[1])
                call("desktop_key", key="cmd+a")
                phrase = "Guest only · 测试"
                call("desktop_type", text=phrase)
                call("desktop_scroll", x=field[0], y=field[1], delta=10)
                call("desktop_click", x=button[0], y=button[1])
                value = shell("""
                    for i in $(seq 1 50); do test ! -s result.txt || break; sleep 0.1; done
                    cat result.txt
                """)
                self.assertEqual(value, phrase)
                call("desktop_click", x=field[0], y=field[1])
                call("desktop_key", key="cmd+a")
                call("desktop_type", text="Paste check", mode="paste")
                call("desktop_click", x=button[0], y=button[1])
                self.assertEqual(shell("""
                    for i in $(seq 1 50); do grep -q 'Paste check' result.txt && break; sleep 0.1; done
                    cat result.txt
                """), "Paste check")
                call("desktop_discard")
                self.assertFalse(json.loads(call("desktop_status")["text"])["active"])
                self.assertEqual(set(os.listdir(root)), {".git", "GuestForm.swift", "Probe.swift"})
            finally:
                process.stdin.close()
                process.stdout.close()
                process.wait(timeout=90)
            self.assertEqual(process.returncode, 0)
