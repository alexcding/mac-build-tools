import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from Scripts import network  # noqa: F401  Puts the scripts on the path.
import runner_mirror as mirror
import runner_warm as warm


class WarmTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.kept = mirror.Kept(self.root / "Kept.noindex")
        self.place = self.kept.place("a", "1" * 32)
        for name, value in (("toolchain", lambda *_: "one"), ("SPARE", 0)):
            change = patch.object(warm, name, value)
            change.start()
            self.addCleanup(change.stop)

    def write(self, folder, files):
        for name, text in files.items():
            path = folder / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

    def run_once(self, files, *, lane=0, built=True, makes=()):
        """What a run finds in its folders, before it builds."""
        folders = warm.Warm(self.place / f"Warm-{lane}.noindex")
        with tempfile.TemporaryDirectory(dir=self.root) as tmp:
            root = self.last = Path(tmp)
            before = folders.take(root)
            fresh = root / ("fresh" if before is not None else "project")
            fresh.mkdir()
            self.write(fresh, files)
            sent = warm.update(fresh, root / "project", before) if before is not None else sorted(warm.names(root / "project"))
            found = {str(path.relative_to(root)): (path.read_text(), path.stat().st_ino, path.stat().st_mtime_ns)
                     for path in root.rglob("*") if path.is_file()}
            self.write(root, {name: text.replace("HERE", str(root) + "/x") for name, text in dict(makes).items()})
            if built is not None:
                folders.keep(root, sent, built)
            return before is not None, found

    def test_the_next_run_finds_only_the_changes(self):
        made = {"DerivedData/built": "1", "project/src/.build/out": "tool", "home/secret": "x", "DerivedData/Logs/log": "x",
                "project/src/recorded": "by a test", "project/new/recorded": "x"}
        ignore = {".gitignore": ".build\n"}
        first = self.run_once({**ignore, "src/a": "a", "src/b": "b", "gone/c": "c"}, makes=made)
        self.assertFalse(first[0])
        again, found = self.run_once({**ignore, "src/a": "a", "src/b": "changed", "d": "d"})
        self.assertTrue(again)
        self.assertEqual({name: value[0] for name, value in found.items()},
                         {"project/.gitignore": ".build\n", "project/src/a": "a", "project/src/b": "changed", "project/d": "d", "DerivedData/built": "1", "project/src/.build/out": "tool"})
        # The very same file, which is what tells Xcode that nothing changed.
        self.assertEqual(found["project/src/a"], first[1]["project/src/a"])
        self.assertGreater(found["project/src/b"][2], first[1]["project/src/b"][2])

    def test_a_link_a_build_left_is_never_written_through(self):
        outside = self.root / "outside"
        outside.mkdir()
        self.run_once({"src/a": "a", "one": "1"})
        project = self.place / "Warm-0.noindex/project"
        os.rename(project / "src", project / "old")
        (project / "src").symlink_to(outside)
        (project / "one").unlink()
        (project / "one").symlink_to(outside / "one")
        found = self.run_once({"src/a": "new", "one": "2"})[1]
        self.assertEqual((found["project/src/a"][0], found["project/one"][0], list(outside.iterdir())), ("new", "2", []))

    def test_when_the_folders_are_dropped(self):
        # Two that failed in a row, or one stopped half way, and the next starts afresh.
        def again(built=True):
            return self.run_once({"a": "a"}, built=built)[0]
        self.assertEqual([again(), again(False), again(), again(False), again(False), again(), again(None), again()],
                         [False, True, True, True, True, False, True, False])
        with patch.object(warm, "toolchain", lambda *_: "another Xcode"):
            self.assertFalse(again())
        with patch.object(warm, "SPARE", 1 << 60):
            again()
        self.assertFalse(again())

    def test_a_run_beside_another_starts_with_its_downloads(self):
        self.run_once({"a": "a"}, makes={"SourcePackages/one": "package", "SourcePackages/workspace-state.json": "HERE", "Caches/cargo/registry/two": "crate", "DerivedData/x": "x"})
        first, found = self.run_once({"a": "a"}, lane=1)
        # A package names its folder, which is now the new run's.
        named = found["SourcePackages/workspace-state.json"][0]
        self.assertEqual(named, str(self.last) + "/x")
        self.assertEqual((first, {name: value[0] for name, value in found.items()}),
                         (False, {"project/a": "a", "SourcePackages/one": "package", "SourcePackages/workspace-state.json": named, "Caches/cargo/registry/two": "crate"}))
        # One build over the limit is all that goes, and never the project it is in.
        entries = self.kept.entries()
        self.assertEqual(entries[-1][2], self.place)
        # What was used longest ago goes first, and a project in use stays whole.
        self.assertEqual(self.kept.usage()["projects"], 1)
        os.utime(self.place / "Warm-0.noindex/state.json")
        self.kept.prune(0, using=lambda: [self.place])
        self.assertTrue((self.place / "Warm-0.noindex").exists())
        oldest = next(folder for _, _, folder in self.kept.entries() if folder.name.startswith("Warm-"))
        self.assertEqual(oldest.name, "Warm-0.noindex")
        self.kept.prune(sum(size for _, size, _ in self.kept.entries()) - 1)
        self.assertFalse(oldest.exists())
        self.assertTrue((self.place / "Warm-1.noindex").exists())


    def test_runs_of_one_repository_each_use_their_own_copy(self):
        import io
        import tarfile

        def sent(files):
            stream = io.BytesIO()
            with tarfile.open(fileobj=stream, mode="w:gz") as archive:
                for name, text in files.items():
                    item = tarfile.TarInfo(name)
                    item.size = len(text)
                    archive.addfile(item, io.BytesIO(text))
            return stream, mirror.index(stream)

        def merge(copy, files):
            stream, wanted = sent(files)
            missing, part, out = copy.missing(wanted), io.BytesIO(), tempfile.TemporaryFile()
            self.addCleanup(out.close)
            mirror.difference(stream, set(missing), part)
            return lambda: (copy.merge(wanted, missing, part, out, 1 << 20), missing)[1]
        with mirror.Mirror(self.place) as copy:
            merge(copy, {"same": b"1", "a": b"1"})()
        with mirror.Mirror(self.place) as one, mirror.Mirror(self.place) as two:
            first, second = merge(one, {"same": b"1", "a": b"2"}), merge(two, {"same": b"3", "b": b"3"})
            # The other changes the shared copy between this one's question and its answer.
            second()
            self.assertEqual(first(), ["a"])
        self.assertEqual(sorted(path.name for path in self.place.iterdir()), ["copy.tar.gz", "index.json"])


if __name__ == "__main__":
    unittest.main()
