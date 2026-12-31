"""Pictures of the app under test while someone looks at its run: the simulator's screen or the app's own windows."""
import contextlib
import json
import os
from pathlib import Path
import select
import subprocess as sp
import threading
import time

import runner_wire as wire

LIMIT = 8 << 20
# The app marks a run it is showing about every second.
FRESH = 8


def watched(frame):
    try:
        return time.time() - frame.with_suffix(".watch").stat().st_mtime < FRESH
    except OSError:
        return False


def tool():
    """The app's own command beside these scripts, which has its Screen Recording permission."""
    return Path(__file__).resolve().parents[2] / "MacOS/mbt"


@contextlib.contextmanager
def every(seconds, step):
    """Runs step beside a test until it ends. It returns False to stop early, and its errors never reach the test."""
    stop = threading.Event()

    def loop():
        while not stop.wait(seconds):
            with contextlib.suppress(OSError, ValueError, sp.SubprocessError):
                if step() is False:
                    return

    worker = threading.Thread(target=loop, daemon=True)
    worker.start()
    try:
        yield
    finally:
        stop.set()
        worker.join(15)


def capture(frame, env, *, device=None, folder=None):
    """Takes pictures of a run on this Mac, of its simulator or of the windows of the app built in folder."""
    part = frame.with_name(frame.stem + ".part.jpg")
    command = (["/usr/bin/xcrun", "simctl", "io", device, "screenshot", "--type=jpeg", str(part)] if device
               else [str(tool()), "_app-picture", str(folder), str(part)])

    def step():
        if not watched(frame):
            return
        try:
            if sp.run(command, env=env, stdin=sp.DEVNULL, capture_output=True, timeout=10).returncode == 0:
                part.chmod(0o600)
                os.replace(part, frame)
        finally:
            part.unlink(missing_ok=True)

    return every(1, step)


def follow(peer, frame, run=None):
    """Brings the pictures of a run sent to another Mac here, while the app here shows it."""
    def step():
        if not watched(frame):
            return
        with wire.connect(peer) as sock:
            wire.send(sock, action="picture", id=peer["id"], token=peer["token"], run=run)
            reply = wire.receive(sock)
            if "error" in reply:
                # A host before 0.3.3 knows no pictures.
                return False
            size = reply.get("size")
            if type(size) is not int or not 0 <= size <= LIMIT:
                return False
            if size:
                store(wire.read(sock, size), frame)

    return every(1, step)


def allowed():
    """Whether this Mac may take pictures of an app's windows."""
    return sp.run([str(tool()), "_app-live"], stdin=sp.DEVNULL, capture_output=True, timeout=15).returncode == 0


@contextlib.contextmanager
def live(frame, env, folder):
    """Keeps the picture of an open app current, several times a second, while someone looks at it.

    Yields what passes clicks and keys on to the app, or nothing where this Mac does not allow them."""
    # It ends when its input closes, so none is left if this process goes.
    child = sp.Popen([str(tool()), "_app-live", str(folder), str(frame)], env=env, stdin=sp.PIPE,
                     stdout=sp.PIPE, stderr=sp.DEVNULL, bufsize=0)

    def put(events):
        # Lines too long for a click are refused, and one that ended takes none.
        lines = [json.dumps(event).encode() for event in events]
        with contextlib.suppress(OSError, ValueError):
            child.stdin.write(b"".join(line + b"\n" for line in lines if len(line) < 1024))
    try:
        with child.stdout:
            takes = child.stdout.readline().strip() == b"input"
        yield put if takes else None
    finally:
        with contextlib.suppress(OSError):
            child.stdin.close()
        try:
            child.wait(5)
        except sp.TimeoutExpired:
            child.kill()
            child.wait()


def store(data, frame):
    part = frame.with_suffix(".part")
    part.write_bytes(data)
    part.chmod(0o600)
    os.replace(part, frame)


@contextlib.contextmanager
def stream(peer, frame, run=None):
    """Brings every new picture of an app open on another Mac here, over one connection, while the app here shows it.

    What is clicked and typed on it goes back the same way, from a pipe beside the picture."""
    stop, pipe = threading.Event(), frame.with_suffix(".input")

    def look():
        with wire.connect(peer) as sock:
            wire.send(sock, action="watch", id=peer["id"], token=peer["token"], run=run)
            source, rest = None, b""
            try:
                while not stop.is_set() and watched(frame):
                    ready = [sock] if sock.pending() else select.select([sock] + ([source] if source is not None else []), [], [], 0.5)[0]
                    if source in ready:
                        *lines, rest = (rest + os.read(source, 8192)).split(b"\n")
                        # One that is no input is dropped, not the ones beside it.
                        events = []
                        for line in lines:
                            with contextlib.suppress(ValueError):
                                events.append(json.loads(line))
                        for start in range(0, len(events), 20):
                            wire.send(sock, input=events[start:start + 20])
                    if sock not in ready:
                        continue
                    reply = wire.receive(sock)
                    size = reply.get("size")
                    if type(size) is not int or not 0 <= size <= LIMIT:
                        raise ValueError("Invalid picture.")
                    if size:
                        store(wire.read(sock, size), frame)
                    if reply.get("input") is True and source is None:
                        pipe.unlink(missing_ok=True)
                        os.mkfifo(pipe, 0o600)
                        # Open both ways, so it does not end when the page that writes to it does.
                        source = os.open(pipe, os.O_RDWR | os.O_NONBLOCK)
            finally:
                if source is not None:
                    pipe.unlink(missing_ok=True)
                    os.close(source)

    def loop():
        while not stop.wait(0.3):
            if watched(frame):
                try:
                    look()
                except (OSError, ValueError):
                    # The app stays open there. Look again shortly.
                    stop.wait(1)

    worker = threading.Thread(target=loop, daemon=True)
    worker.start()
    try:
        yield
    finally:
        stop.set()
        worker.join(15)
