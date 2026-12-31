import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from Scripts import network
import disposable


class DisposableLocations(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.base = self.home / "Library" / "Relay"
        self.base.mkdir(parents=True)
        self.target = self.home / "temporary"
        self.target.mkdir()
        self.folder = self.home / "with spaces"
        self.folder.mkdir()
        self.file = self.folder / "test"
        self.file.write_text("initial")

    def chosen(self, paths):
        (self.base / "mirror-mac.json").write_text(json.dumps(paths))
        return disposable.sources(home=self.home, base=self.base)

    def test_relative_clone(self):
        items = self.chosen(["with spaces"])
        self.assertEqual(disposable.snapshot(items, self.target), (1, 7))
        copy = self.target / "with spaces" / "test"
        self.assertEqual(copy.read_text(), "initial")
        copy.write_text("updated")
        self.assertEqual(self.file.read_text(), "initial")

    def test_check_removes_only_disposable_versions(self):
        self.chosen(["with spaces"])
        custom = self.home / "other"
        custom.mkdir()
        (self.base / "locations.json").write_text(json.dumps({"derived": str(custom)}))
        with patch.object(disposable.runner_wire, "BASE", self.base), patch.object(Path, "home", return_value=self.home):
            disposable.check()
        self.assertEqual(list(custom.iterdir()), [])
        self.assertEqual(list((self.base / "Local/Sessions.noindex").iterdir()), [])
        self.assertEqual(self.file.read_text(), "initial")

    def test_invalid_paths(self):
        for paths in [["."], [".."], ["/"], ["Library"], ["Library/Relay"],
                      ["with spaces", "with spaces/test"], ["missing"]]:
            with self.assertRaises((ValueError, FileNotFoundError)):
                self.chosen(paths)
        (self.folder / "alias").symlink_to(self.file)
        with self.assertRaises(ValueError):
            disposable.snapshot(self.chosen(["with spaces"]), self.target)
        with self.assertRaises(ValueError):
            disposable.snapshot(self.chosen(["temporary"]), self.target)

    def test_engine_selection(self):
        with patch.object(network, "peers", return_value=self.base / "Runners"):
            self.assertIsNone(network.selected_server(self.base))
            (self.base / "default-server").write_text("mini\n")
            # Never here instead, which is what the person switched off.
            with self.assertRaisesRegex(ValueError, "not paired"):
                network.selected_server(self.base)
            (self.base / "Runners").mkdir()
            (self.base / "Runners/mini.json").write_text("{}")
            self.assertEqual(network.selected_server(self.base), "mini")
        self.assertEqual(network.selected_engine(self.base), "mac")
        setting = self.base / "local-engine"
        setting.write_text("tart")
        self.assertEqual(network.selected_engine(self.base), "tart")
        setting.write_text("unknown")
        with self.assertRaises(ValueError):
            network.selected_engine(self.base)
