import contextlib
import io
import json
from pathlib import Path
import subprocess as sp
import tempfile
import unittest
from unittest.mock import patch

from Scripts import network
import agents
import runner_choices as choices
import runner_wire as wire


class AgentsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        for target, value in ((wire, self.root / "Base"),):
            change = patch.object(target, "BASE", value)
            change.start()
            self.addCleanup(change.stop)
        self.home, self.project = self.root / "home", self.root / "work"
        (wire.BASE / "Runners").mkdir(parents=True)
        (wire.BASE / "Runners/mini.json").write_text("{}")
        (self.project / "mac/App.xcodeproj").mkdir(parents=True)
        (self.project / ".git").mkdir()
        self.home.mkdir()

    def told(self, line, tool="Bash", **given):
        call = {"tool_name": tool, "cwd": str(self.project), "tool_input": given or {"command": line}}
        with contextlib.redirect_stderr(io.StringIO()) as text:
            code = agents.hook(io.StringIO(json.dumps(call)))
        self.assertEqual(code, 2 if text.getvalue() else 0)
        return text.getvalue()

    def test_what_goes_to_the_other_mac(self):
        (wire.BASE / "agents-host").write_text("mini")
        base = "xcodebuild test -project mac/App.xcodeproj -scheme App"
        run = "test --host mini --project mac/App.xcodeproj --scheme App"
        for line, words in (
                (base, run), (base + " -destination 'platform=macOS' 2>&1 | tail -5", run),
                ("cd mac && xcodebuild -project App.xcodeproj -scheme App test", run), ("cd mac; xcodebuild test -scheme App", run),
                (f"cd {self.project}/mac && FOO=1 rtk xcrun xcodebuild test -scheme App", run),
                (f"bash -lc \"{base}\"", run), (base + " -only-testing:AppTests", run),
                (base + " -only-testing:AppUITests/Login", run), (base + " -testPlan 'All UI'", run + " --plan 'All UI'"),
                (base + " -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.1'", run + " --ios 'iPhone 17' --os 27.1"),
                ("mbt test --project mac/App.xcodeproj --scheme App", run),
                ("open /x/Build/Products/Debug/App.app", "run --host mini"),
                ("xcodebuild -project mac/App.xcodeproj -scheme App build && /x/Build/Products/Debug/App.app/Contents/MacOS/App &",
                 "run --host mini --project mac/App.xcodeproj --scheme App")):
            with self.subTest(line):
                text = self.told(line)
                self.assertIn(words + "\n", text) if words.startswith("test") else self.assertIn(words, text)
                self.assertIn(f"cd {self.project} && ", text)
        for line in ("xcodebuild build -scheme App", "swift test", "cargo test", base + " -only-testing:AppTests/One", base + " -only-testing:AppTests/One/two",
                     base + " -destination 'platform=iOS,name=My iPhone'", base + " -destination id=00008110-000", "MBT_LOCAL=1 " + base,
                     "xcodebuild build-for-testing -scheme App", "echo 'xcodebuild test'", "grep -rn 'xcodebuild test' .", "cat <<'E'\nxcodebuild test\nE",
                     "git commit -m 'run xcodebuild test'", "open README.md", "open -a Safari", "echo 'unclosed",
                     "xcrun simctl launch booted a.b", "open /x/Build/Products/Debug-iphonesimulator/App.app", "mbt " + run):
            with self.subTest(line):
                self.assertEqual(self.told(line), "")
        # Behind a Makefile or a script, too.
        (self.project / "Makefile").write_text("P := x\nbuild:\n\txcodebuild build -scheme App\n.PHONY: test\nci: build test\ntest: build\n"
                                               "\t@cd mac && xcodebuild test \\\n\t  -scheme App | tail\nunit:\n\tswift test\n")
        (self.project / "run-tests.sh").write_text("#!/bin/sh\nset -e\nxcodebuild test -project \"$P\" -scheme \"$S\"\n")
        (self.project / "tool.sh").write_text("case $1 in test) xcodebuild test -project mac/App.xcodeproj -scheme App ;; esac\n")
        for line in ("make test", "make ci 2>&1 | tail", "make -C . test", "./tool.sh test", "sh tool.sh test"):
            with self.subTest(line):
                self.assertIn(run + "\n", self.told(line))
        for line in ("timeout -k 5 900 " + base, "nohup " + base + " &", "nice -n 10 " + base, "arch -arm64 " + base, "sudo -u me " + base,
                     "# run the app's tests\n" + base, base + " # it's slow", "bash -euo pipefail ./tool.sh test", "/usr/bin/time -l " + base):
            with self.subTest(line):
                self.assertIn(run, self.told(line))
        self.assertEqual(self.told("echo '# not a comment' && ls #" + base), "")
        self.assertIn("--project PATH.xcodeproj --scheme SCHEME", self.told("./run-tests.sh"))
        for line in ("make", "make build", "make unit", "make nothing", "./tool.sh build", "cat run-tests.sh", "MBT_LOCAL=1 make test", "./gone-test.sh"):
            with self.subTest(line):
                self.assertEqual(self.told(line), "")
        self.assertIn("--project PATH.xcodeproj", self.told("", "mcp__xcode__RunAllTests", workspaceIdentifier="w"))
        self.assertEqual(self.told("", "mcp__xcode__RunSomeTests", tests=[{"targetName": "AppTests"}]), "")
        file = self.project / "mac/App.xcodeproj/project.pbxproj"
        file.write_text("SDKROOT = macosx;")
        self.assertIn("run --host mini", self.told("", "mcp__xcode__RunProject", workspaceIdentifier="w"))
        file.write_text("SDKROOT = iphoneos;")
        self.assertEqual(self.told("", "mcp__xcode__RunProject", workspaceIdentifier="w"), "")
        # Off, unpaired, or given something else, nothing is held up.
        self.assertEqual(agents.hook(io.StringIO("not json")), 0)
        self.assertEqual(agents.hook(io.StringIO("[]")), 0)
        (wire.BASE / "Runners/mini.json").unlink()
        self.assertEqual(self.told(base), "")

    def test_on_and_off_leave_everything_else_alone(self):
        claude, codex = self.home / ".claude/settings.json", self.home / ".codex/hooks.json"
        own = {"matcher": "Bash", "hooks": [{"type": "command", "command": "mine"}]}
        before = {"model": "é", "hooks": {"PreToolUse": [own], "Stop": []}, "last": 1}
        for path, value in ((claude, before), (codex, {})):
            path.parent.mkdir()
            path.write_text(json.dumps(value))
            path.chmod(0o640)
        self.assertEqual(agents.choose("mini", self.home), ["Claude", "Codex"])
        agents.choose("mini", self.home)
        now = json.loads(claude.read_text())
        self.assertEqual((list(now), len(now["hooks"]["PreToolUse"]), now["hooks"]["PreToolUse"][0]), (list(before), 2, own))
        self.assertEqual((claude.stat().st_mode & 0o777, choices.host()), (0o640, "mini"))
        words = [self.home / folder / "mac-build-tools/SKILL.md" for folder in (".claude/skills", ".agents/skills")]
        self.assertTrue(all("--host mini" in path.read_text() for path in words))
        # What is shown is what was written.
        self.assertEqual((agents.shown("mini", self.home).count("now "), agents.shown("other", self.home).count("new file")), (4, 2))
        text = agents.shown("mini", self.home)
        self.assertIn(json.dumps(now["hooks"]["PreToolUse"][1], indent=2), text)
        self.assertTrue(all(path.read_text().strip() in text for path in words))
        agents.choose(None, self.home)
        self.assertEqual((json.loads(claude.read_text()), json.loads(codex.read_text()), choices.host()), (before, {"hooks": {}}, None))
        self.assertFalse(any(path.parent.exists() for path in words))
        # What cannot be read, or is someone's own, is never written over, and the switch stays off.
        words[1].parent.mkdir(parents=True)
        words[1].write_text("my own skill")
        with self.assertRaisesRegex(ValueError, "Another skill"):
            agents.choose("mini", self.home)
        self.assertEqual((json.loads(claude.read_text()), choices.host()), (before, None))
        words[1].unlink()
        codex.write_text("{ // mine\n}")
        with self.assertRaisesRegex(ValueError, "left as it is"):
            agents.choose("mini", self.home)
        self.assertEqual((json.loads(claude.read_text()), codex.read_text()), (before, "{ // mine\n}"))

    def test_tests_and_apps_are_chosen_apart_and_for_one_project(self):
        test, app = "xcodebuild test -project mac/App.xcodeproj -scheme App", "open /x/Build/Products/Debug/App.app"
        (self.home / ".claude").mkdir()
        words = self.home / ".claude/skills/mac-build-tools/SKILL.md"
        def goes():
            return bool(self.told(test)), bool(self.told(app))
        def installed():
            return agents.MARK in (self.home / ".claude/settings.json").read_text(), words.exists()
        agents.choose("mini", self.home)
        self.assertEqual((goes(), installed(), (wire.BASE / "agents-host").exists()), ((True, True), (True, True), False))
        agents.allow(self.home, apps=False)
        self.assertEqual((goes(), "Mac apps" in words.read_text(), choices.host("run")), ((True, False), False, None))
        # With neither left the switch is off, and nothing of it stays behind.
        agents.allow(self.home, tests=False)
        self.assertEqual((goes(), installed(), choices.read()["on"], choices.read()["host"]), ((False, False), (False, False), False, "mini"))
        agents.choose("mini", self.home)
        self.assertEqual(goes(), (True, True))
        # Its worktrees are the same project.
        key = choices.sent(self.project, "mac/App.xcodeproj")
        self.assertEqual({name: choices.read()["projects"][key][name] for name in ("name", "path")}, dict(name="App", path=str(self.project)))
        agents.allow(self.home, key, tests=False)
        self.assertEqual((goes(), f"Tests of `{self.project}`" in words.read_text()), ((False, True), True))
        with patch.object(Path, "cwd", return_value=self.project):
            self.assertIsNone(network.selected_server())
        choices.sent(self.project, "Other.xcodeproj")
        self.assertEqual((choices.read()["projects"][key]["name"], choices.read()["projects"][key]["tests"]), ("App", False))
        agents.forget(key, self.home)
        self.assertEqual((goes(), choices.read()["projects"], "as if this skill" in words.read_text()), ((True, True), {}, False))
        with self.assertRaisesRegex(ValueError, "Unknown project"):
            agents.allow(self.home, "0" * 32, tests=True)

    def test_the_earlier_choice_for_ones_own_tests_stands_until_the_switch_is_used(self):
        (self.home / ".claude").mkdir()
        old = wire.BASE / "default-server"
        old.write_text("mini")
        with patch.object(Path, "cwd", return_value=self.project):
            self.assertEqual((network.selected_server(), choices.host("test")), ("mini", None))
            key = choices.sent(self.project, "App.xcodeproj")
            self.assertEqual(network.selected_server(), "mini")
            agents.allow(self.home, key, tests=False)
            self.assertIsNone(network.selected_server())
            agents.allow(self.home, key, tests=True)
            agents.choose("mini", self.home)
            agents.choose(None, self.home)
            self.assertIsNone(network.selected_server())
        self.assertFalse(old.exists())

    def test_the_installed_line_stops_only_what_it_should(self):
        (wire.BASE / "agents-host").write_text("mini")
        tool = self.root / "it's a tool"
        tool.write_text("#!/bin/sh\ncat > \"$(dirname \"$0\")/got\"\necho no >&2\nexit 2\n")
        tool.chmod(0o755)
        with patch.object(agents, "tool", return_value=tool):
            line = agents.entry("Claude")["hooks"][0]["command"]
        def give(command):
            return sp.run(["/bin/sh", "-c", line], input=json.dumps({"tool_input": {"command": command}}), text=True, capture_output=True)
        self.assertEqual((give("ls").returncode, (self.root / "got").exists()), (0, False))
        stopped = give("xcodebuild test \\n 'x'")
        self.assertEqual((stopped.returncode, stopped.stderr), (2, "no\n"))
        self.assertEqual(json.loads((self.root / "got").read_text())["tool_input"]["command"], "xcodebuild test \\n 'x'")
        # The app moved or was deleted.
        tool.unlink()
        self.assertEqual(give("xcodebuild test").returncode, 0)
