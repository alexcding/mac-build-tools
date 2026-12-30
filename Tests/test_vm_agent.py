import contextlib
import json
from pathlib import Path
import subprocess as sp
import sys
import unittest
from unittest.mock import patch

from Scripts import vm_agent as agent


class AgentTests(unittest.TestCase):
    def setUp(self):
        self.vm = agent.Desktop(Path("/project"), Path("/library/readonly.nosync"), False)
        self.addCleanup(self.vm.discard)

    def test_protocol_advertises_only_offline_guest_tools_and_is_lazy(self):
        messages = [{"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
                    {"method": "notifications/initialized"}, {"id": 2, "method": "tools/list"},
                    {"id": 3, "method": "tools/call", "params": {"name": "desktop_status"}}]
        command = [sys.executable, "-I", "-B", str(Path(agent.__file__).with_name("vm_cli.py")),
                   "agent", "--root", "/invalid"]
        result = sp.run(command, text=True, input="".join(json.dumps(m) + "\n" for m in messages),
                        capture_output=True, check=True, timeout=10)
        init, tools, state = [json.loads(line)["result"] for line in result.stdout.splitlines()]
        self.assertEqual(init["protocolVersion"], "2025-03-26")
        self.assertEqual({tool["name"] for tool in tools["tools"]},
                         {"desktop_status", "desktop_run", "desktop_discard", "desktop_screenshot",
                          "desktop_click", "desktop_drag", "desktop_scroll", "desktop_key", "desktop_type"})
        self.assertFalse(json.loads(state["content"][0]["text"])["active"])
        self.assertNotIn("Starting", result.stderr)

    def test_no_host_tools_or_untrusted_paths_ever_reach_the_runner(self):
        with patch.object(self.vm, "start") as start:
            for name, args in [("testrelay_run", {"argv": ["echo"]}), ("desktop_run", {}),
                               ("desktop_run", {"argv": ["echo"], "image": "/evil"}),
                               ("desktop_run", {"argv": [True]}), ("desktop_run", {"argv": ["a\0b"]}),
                               ("desktop_status", {"root": "/other"}), ("desktop_discard", [])]:
                reply = agent.response(self.vm, {"id": 2, "method": "tools/call",
                                                 "params": {"name": name, "arguments": args}})
                self.assertTrue(reply["result"]["isError"])
            start.assert_not_called()

    def test_calls_share_one_project_until_discard_and_timeout_unwinds_it(self):
        starts = []
        stops = []

        @contextlib.contextmanager
        def desktop(folder, window):
            name = f"guest-{len(starts)}"
            starts.append(name)
            try:
                yield name
            finally:
                stops.append(name)

        argv = ["echo", "not expanded; $(false)"]
        with patch.object(agent.setup, "configure_tart"), patch.object(agent.setup, "inspect_image"), \
                patch.object(agent.probe, "vm_slot", side_effect=lambda *_: contextlib.nullcontext()), \
                patch.object(agent.runner, "pack_source") as snapshot, \
                patch.object(agent.runner, "desktop", side_effect=desktop), \
                patch.object(agent.runner, "run_guest", return_value=0), \
                patch.object(sp, "check_output", side_effect=[
                    b"ok\n0\n", b"oops\n65\n", sp.TimeoutExpired(["tart"], 600)]) as execute:
            text, error = self.vm.call("desktop_run", {"argv": argv})
            self.assertFalse(error)
            self.assertIn("ok", text)
            self.assertEqual(execute.call_args.args[0][:3], ["tart", "exec", "guest-0"])
            self.assertEqual(execute.call_args.args[0][-2:], argv)
            self.assertTrue(self.vm.call("desktop_run", {"argv": ["false"]})[1])
            self.assertEqual(snapshot.call_count, 1)
            self.vm.call("desktop_discard", {})
            self.assertEqual(stops, ["guest-0"])
            with self.assertRaises(sp.TimeoutExpired):
                self.vm.call("desktop_run", {"argv": argv})
            self.assertEqual(stops, ["guest-0", "guest-1"])
            self.assertIsNone(self.vm.name)
            self.assertEqual(snapshot.call_count, 2)

    def test_unpack_failure_discards_the_session_without_a_local_retry(self):
        closed = []
        @contextlib.contextmanager
        def guest(*args, **kwargs):
            try:
                yield "private"
            finally:
                closed.append(True)
        with patch.object(agent.setup, "configure_tart"), patch.object(agent.setup, "inspect_image"), \
                patch.object(agent.probe, "vm_slot", return_value=contextlib.nullcontext()), \
                patch.object(agent.runner, "pack_source"), patch.object(agent.runner, "desktop", guest), \
                patch.object(agent.runner, "run_guest", return_value=1), patch.object(sp, "check_output") as execute:
            reply = agent.response(self.vm, {"id": 2, "method": "tools/call",
                                             "params": {"name": "desktop_run", "arguments": {"argv": ["echo"]}}})
            self.assertTrue(reply["result"]["isError"])
            self.assertEqual(closed, [True])
            execute.assert_not_called()
            self.assertIsNone(self.vm.name)
