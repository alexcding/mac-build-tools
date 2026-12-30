import json
from pathlib import Path
import tempfile
import unittest

from Scripts import network
import mirrors


class Mirrors(unittest.TestCase):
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
        return mirrors.sources("mac", home=self.home, base=self.base)

    def test_relative_clone(self):
        items = self.chosen(["with spaces"])
        self.assertEqual(mirrors.sources("tart", home=self.home, base=self.base), [])
        self.assertEqual(mirrors.snapshot(items, self.target), (1, 7))
        copy = self.target / "with spaces" / "test"
        self.assertEqual(copy.read_text(), "initial")
        copy.write_text("updated")
        self.assertEqual(self.file.read_text(), "initial")

    def test_invalid_paths(self):
        for paths in [["."], [".."], ["/"], ["Library"], ["Library/Relay"],
                      ["with spaces", "with spaces/test"], ["missing"]]:
            with self.assertRaises((ValueError, FileNotFoundError)):
                self.chosen(paths)
        (self.folder / "alias").symlink_to(self.file)
        with self.assertRaises(ValueError):
            mirrors.snapshot(self.chosen(["with spaces"]), self.target)
        with self.assertRaises(ValueError):
            mirrors.snapshot(self.chosen(["temporary"]), self.target)

    def test_engine_selection(self):
        self.assertEqual(network.selected_engine(self.base), "mac")
        setting = self.base / "local-engine"
        setting.write_text("tart")
        self.assertEqual(network.selected_engine(self.base), "tart")
        setting.write_text("unknown")
        with self.assertRaises(ValueError):
            network.selected_engine(self.base)
