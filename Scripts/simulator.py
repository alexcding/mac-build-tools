"""An iOS simulator of a run's own on this Mac: made for it, and deleted with it whatever came of it."""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess as sp
import sys
import threading
import time
import uuid

# Only devices with this name are ever deleted. The number is the process that made one.
PREFIX = "Mac Build Tools Test "
# Those this process made and could not delete.
left = set()


def simctl(env, *args, timeout=120):
    try:
        done = sp.run(["/usr/bin/xcrun", "simctl", *args], env=env, stdin=sp.DEVNULL, capture_output=True, timeout=timeout)
    except sp.TimeoutExpired:
        raise ValueError(f"The simulator did not answer in {timeout} seconds.") from None
    if done.returncode:
        lines = done.stderr.decode(errors="replace").strip().splitlines()
        raise ValueError(f"The simulator could not be used. {lines[-1][:200] if lines else ''}".strip())
    return done.stdout.decode(errors="replace")


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def remove(env, udid):
    with contextlib.suppress(ValueError, OSError):
        # It may not be running, which is an error here.
        simctl(env, "shutdown", udid, timeout=60)
    simctl(env, "delete", udid)


def sweep(env):
    """Delete the devices of runs that were ended before they could."""
    for devices in json.loads(simctl(env, "list", "devices", "-j"))["devices"].values():
        for device in devices:
            made = re.fullmatch(re.escape(PREFIX) + r"(\d+)-[0-9a-f]{8}", device["name"])
            if made and (device["udid"] in left or not alive(int(made[1]))):
                remove(env, device["udid"])
                left.discard(device["udid"])


def discard(env, udid):
    """Delete a device behind what runs here. Shutting it down takes seconds that nobody has to wait for."""
    # The run's own folders go meanwhile.
    env = {key: value for key, value in env.items() if key in ("PATH", "LANG", "DEVELOPER_DIR")} | {"HOME": str(Path.home())}

    def work():
        try:
            remove(env, udid)
        except (ValueError, OSError) as error:
            left.add(udid)
            print(f"The test's simulator was not deleted, and will be before the next iOS test. {error}", file=sys.stderr)

    # Python waits for it before it exits, also when what starts it is a thread nobody waits for, as the host's are.
    worker = threading.Thread(target=work, daemon=False)
    worker.start()
    return worker


def choose(runtimes, model, version):
    """The device type and runtime for a model by name, in the version asked for or the newest that has it."""
    def number(runtime):
        return tuple(int(part) for part in re.findall(r"\d+", runtime["version"]))

    wanted = tuple(int(part) for part in version.split(".")) if version else ()
    ready = [r for r in runtimes if r.get("platform") == "iOS" and r.get("isAvailable") and number(r)[:len(wanted)] == wanted]
    if not ready:
        raise ValueError(f"No iOS {version} simulator is installed on the Mac running the test.".replace("  ", " "))
    for runtime in sorted(ready, key=number, reverse=True):
        for kind in runtime.get("supportedDeviceTypes", []):
            if kind["name"] == model:
                return kind["identifier"], runtime["identifier"]
    names = [kind["name"] for kind in max(ready, key=number).get("supportedDeviceTypes", []) if kind["name"].startswith("iPhone")]
    raise ValueError(f"No simulator named {model} there. Try {', '.join(names[-4:]) or 'another model'}.")


def helper(env):
    """The program that shows a simulator's screen and touches it, without the Simulator app. It is built once for each Xcode,
    as it uses what Xcode keeps to itself. device-helper/MANIFEST.json says where it is from."""
    source = Path(__file__).resolve().parent / "device-helper"
    key = hashlib.sha256(sp.check_output(["/usr/bin/xcodebuild", "-version"], env=env, timeout=60))
    key.update((source / "MANIFEST.json").read_bytes())
    folder = Path.home() / "Library/Caches/com.alexcding.macbuildtools/device-helper" / key.hexdigest()[:16]
    program = folder / "synara-device-helper"
    if not program.exists():
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        done = sp.run(["/bin/bash", str(source / "build.sh"), str(folder)], env=env, stdin=sp.DEVNULL, capture_output=True, timeout=300)
        if done.returncode:
            lines = [line for line in done.stderr.decode(errors="replace").splitlines() if "error" in line]
            raise ValueError(f"The simulator’s screen cannot be shown with this Xcode. {lines[0][:200] if lines else ''}".strip())
    return program


@contextlib.contextmanager
def booted(env, udid):
    """Starts the simulator beside what runs here. What it gives waits until it is ready."""
    with sp.Popen(["/usr/bin/xcrun", "simctl", "bootstatus", udid, "-b"], env=env, stdin=sp.DEVNULL, stdout=sp.DEVNULL, stderr=sp.DEVNULL) as child:
        def ready(cancelled, limit=300):
            deadline = time.monotonic() + limit
            while child.poll() is None:
                if cancelled():
                    raise InterruptedError("App closed.")
                if time.monotonic() > deadline:
                    raise ValueError("The simulator did not start in time.")
                time.sleep(0.1)
            if child.returncode:
                raise ValueError("The simulator did not start.")
        try:
            yield ready
        finally:
            if child.poll() is None:
                child.kill()


@contextlib.contextmanager
def device(env, model, version):
    with contextlib.suppress(ValueError, OSError):
        sweep(env)
    kind, runtime = choose(json.loads(simctl(env, "list", "runtimes", "-j"))["runtimes"], model, version)
    name = f"{PREFIX}{os.getpid()}-{uuid.uuid4().hex[:8]}"
    udid = simctl(env, "create", name, kind, runtime).strip()
    try:
        yield udid
    finally:
        discard(env, udid)
