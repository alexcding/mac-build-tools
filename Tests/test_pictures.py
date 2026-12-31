from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import runner_pictures as pictures  # noqa: E402


class PictureTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.frame = Path(tmp.name) / "RUN.jpg"

    def steps(self, call):
        """The step the loop would run, without its thread."""
        with patch.object(pictures, "every", side_effect=lambda _, step: step):
            return call()

    def test_nothing_is_taken_until_someone_looks(self):
        def shoot(command, **_):
            Path(command[-1]).write_bytes(b"new")
            return pictures.sp.CompletedProcess(command, 0)
        step = self.steps(lambda: pictures.capture(self.frame, {}, device="MADE"))
        with patch.object(pictures.sp, "run", side_effect=shoot) as run:
            step()
            run.assert_not_called()
            self.frame.with_suffix(".watch").touch()
            step()
            self.assertIn("MADE", run.call_args.args[0])
        self.assertEqual(self.frame.read_bytes(), b"new")
        self.assertEqual(sorted(p.name for p in self.frame.parent.iterdir()), ["RUN.jpg", "RUN.watch"])

    def test_a_failure_never_reaches_the_test(self):
        calls = []
        def fail():
            calls.append(1)
            raise OSError("gone")
        with pictures.every(0.01, fail):
            time.sleep(0.1)
        self.assertGreater(len(calls), 1)

    def test_an_older_host_is_asked_once(self):
        self.frame.with_suffix(".watch").touch()
        step = self.steps(lambda: pictures.follow({"id": "a", "token": "b"}, self.frame))
        for reply in ({"error": "Runner busy."}, {"size": pictures.LIMIT + 1}, {"size": "9"}):
            with patch.object(pictures.wire, "connect"), patch.object(pictures.wire, "send"), \
                    patch.object(pictures.wire, "receive", return_value=reply):
                self.assertIs(step(), False)
        self.assertFalse(self.frame.exists())


if __name__ == "__main__":
    unittest.main()
