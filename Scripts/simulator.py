"""An iOS simulator of a run's own on this Mac: made for it, and deleted with it whatever came of it."""
import contextlib
import json
import os
import re
import subprocess as sp
import sys
import uuid

# Only devices with this name are ever deleted. The number is the process that made one.
PREFIX = "Mac Build Tools Test "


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
            if made and not alive(int(made[1])):
                remove(env, device["udid"])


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
        try:
            remove(env, udid)
        except (ValueError, OSError) as error:
            print(f"The test's simulator was not deleted, and will be before the next iOS test. {error}", file=sys.stderr)
