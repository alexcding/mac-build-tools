#!/usr/bin/env python3
"""Run the read-only macOS XCUITest against the packaged background probe."""

import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import subprocess as sp
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
TEST = "DesktopProbeUITests/ProbeTests/testObserveBackgroundResult"
DESTINATION = "platform=macOS,arch=" + platform.machine()


def build():
    derived = ROOT / ".build/background-observer"
    sp.run(["xcodebuild", "build-for-testing", "-quiet", "-project",
            "Examples/Probe/DesktopProbe.xcodeproj", "-scheme", "DesktopProbe",
            "-destination", DESTINATION, "-derivedDataPath", derived,
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) TESTRELAY_BACKGROUND_PROBE"],
           cwd=ROOT, check=True)
    products = derived / "Build/Products"
    version = sp.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-version"], text=True).strip()
    return products / f"DesktopProbe_macosx{version}-{platform.machine()}.xctestrun"


def observe(run, pid, viewer):
    settings = plistlib.loads(run.read_bytes())
    test = settings["DesktopProbeUITests"]
    test["EnvironmentVariables"]["TESTRELAY_OBSERVE_PID"] = str(pid)
    test["PreferredScreenCaptureFormat"] = "screenshots"
    # The substituted __TESTROOT__ must still resolve to the products folder.
    with tempfile.NamedTemporaryFile(dir=run.parent, suffix=".xctestrun") as config, \
            tempfile.TemporaryDirectory(dir=run.parent) as temp:
        plistlib.dump(settings, config)
        config.flush()
        result = Path(temp) / "probe.xcresult"
        cmd = ["xcodebuild", "test-without-building", "-xctestrun", config.name,
               "-destination", DESTINATION, "-only-testing:" + TEST,
               "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
               "-resultBundlePath", result]
        runner = sp.Popen(cmd, cwd=ROOT)
        try:
            deadline = time.monotonic() + 40
            while runner.poll() is None:
                if viewer.poll() is not None or time.monotonic() >= deadline:
                    raise SystemExit("The trial stopped before XCUITest completed.")
                time.sleep(0.1)
            if runner.returncode:
                raise SystemExit("XCUITest failed.")
        finally:
            if runner.poll() is None:
                runner.terminate()
                runner.wait()
        summary = json.loads(sp.check_output(["xcrun", "xcresulttool", "get", "test-results",
                                              "summary", "--path", result]))
        if summary.get("passedTests") != 1 or summary.get("failedTests") != 0:
            raise SystemExit("Expected exactly one passing XCUITest.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, nargs="?", default=Path("/Users/Shared/Mac Build Tools.app"))
    tool = parser.parse_args().app.resolve() / "Contents/MacOS/testrelay"
    if not tool.is_file():
        parser.error("Pass the Mac Build Tools.app path printed by Scripts/package.sh.")
    run = build()
    with sp.Popen([tool, "display", "--background", "--virtual-display", "--check"], stdin=sp.PIPE,
                  stderr=sp.PIPE, env=dict(os.environ, TESTRELAY_TEST_OBSERVER="1")) as viewer:
        try:
            observed = False
            for line in viewer.stderr:
                print(line.decode(errors="replace").rstrip(), flush=True)
                if line.startswith(b"testrelay: Observer ready "):
                    observe(run, int(line.split()[-1]), viewer)
                    viewer.stdin.write(b"\x01")
                    viewer.stdin.flush()
                    observed = True
            if viewer.wait() or not observed:
                raise SystemExit("Background check did not pass.")
        finally:
            if viewer.poll() is None:
                viewer.terminate()


if __name__ == "__main__":
    main()
