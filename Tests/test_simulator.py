import contextlib
import io
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import simulator  # noqa: E402


def runtime(version, *models, platform="iOS", ready=True):
    return dict(platform=platform, version=version, isAvailable=ready, identifier="run-" + version,
                supportedDeviceTypes=[dict(name=model, identifier="type-" + model) for model in models])


INSTALLED = [runtime("27.3", "iPhone 18 Pro"), runtime("27.10", "iPhone 18 Pro"), runtime("26.4", "iPhone 18 Pro", "iPhone 12"),
             runtime("28.0", "iPhone 18 Pro", ready=False), runtime("29.0", "iPhone 18 Pro", platform="tvOS")]


class SimulatorTests(unittest.TestCase):
    def test_newest_runtime_with_the_model(self):
        self.assertEqual(simulator.choose(INSTALLED, "iPhone 18 Pro", "")[1], "run-27.10")
        self.assertEqual(simulator.choose(INSTALLED, "iPhone 18 Pro", "27.3")[1], "run-27.3")
        self.assertEqual(simulator.choose(INSTALLED, "iPhone 12", ""), ("type-iPhone 12", "run-26.4"))
        with self.assertRaisesRegex(ValueError, "No iOS 28.0"):
            simulator.choose(INSTALLED, "iPhone 18 Pro", "28.0")
        with self.assertRaisesRegex(ValueError, "Try iPhone 18 Pro"):
            simulator.choose(INSTALLED, "iPhone 99", "")

    def test_only_devices_of_ended_runs_are_swept(self):
        names = {"mine": "iPhone 18 Pro", "near": "Mac Build Tools Test", "live": f"{simulator.PREFIX}{os.getpid()}-0123abcd",
                 "left": f"{simulator.PREFIX}99999999-0123abcd"}
        listed = simulator.json.dumps({"devices": {"r": [dict(udid=key, name=name) for key, name in names.items()]}})
        with patch.object(simulator, "simctl", return_value=listed), patch.object(simulator, "remove") as remove:
            simulator.sweep({})
            remove.assert_called_once_with({}, "left")
            # One of this process's own that would not go is tried again.
            remove.reset_mock()
            remove.side_effect = ValueError("busy")
            with contextlib.redirect_stderr(io.StringIO()):
                simulator.discard({}, "live").join()
            remove.side_effect = None
            simulator.sweep({})
            self.assertEqual({call.args[1] for call in remove.call_args_list}, {"live", "left"})
            self.assertFalse(simulator.left)

    def test_deleted_when_the_run_fails(self):
        def answer(env, *args, **_):
            return simulator.json.dumps({"runtimes": INSTALLED, "devices": {}}) if args[0] == "list" else "MADE\n"
        with patch.object(simulator, "simctl", side_effect=answer), patch.object(simulator, "remove") as remove:
            with self.assertRaises(KeyboardInterrupt), simulator.device({}, "iPhone 18 Pro", "") as udid:
                self.assertEqual(udid, "MADE")
                raise KeyboardInterrupt
            for worker in simulator.threading.enumerate():
                if worker is not simulator.threading.current_thread():
                    worker.join(5)
        remove.assert_called_once_with({"HOME": str(Path.home())}, "MADE")

    def test_a_run_does_not_wait_for_its_device_to_go(self):
        gone = simulator.threading.Event()
        with patch.object(simulator, "remove", side_effect=lambda *_: gone.wait(5)):
            began = simulator.time.monotonic()
            worker = simulator.discard({"TMPDIR": "/gone", "DEVELOPER_DIR": "/X"}, "MADE")
            self.assertLess(simulator.time.monotonic() - began, 1)
            gone.set()
            worker.join()
            made = []
            host = simulator.threading.Thread(target=lambda: made.append(simulator.discard({}, "MADE")), daemon=True)
            host.start()
            host.join()
            self.assertFalse(made[0].daemon, "the app would quit before the device is gone")
            made[0].join()


if __name__ == "__main__":
    unittest.main()
