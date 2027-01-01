"""Pictures of the app under test while someone looks at its run: the simulator's screen or the app's own windows."""
import contextlib
import json
import os
from pathlib import Path
import select
import socket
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


def store(data, frame):
    part = frame.with_suffix(".part")
    part.write_bytes(data)
    part.chmod(0o600)
    os.replace(part, frame)


def tunnel(sock, source, sink, going=lambda: True, silence=None):
    """Bytes both ways, as they come, until either end goes: what source says to the other Mac, and what it says to sink."""
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    heard = asked = time.monotonic()
    while True:
        ready = [sock] if sock.pending() else []
        ready += select.select([source] if ready else [sock, source], [], [], 0 if ready else 0.5)[0]
        now = time.monotonic()
        if now - asked >= 0.5:
            asked = now
            if not going():
                return
        if source in ready:
            data = os.read(source, 1 << 18)
            if not data:
                return
            sock.sendall(data)
        if sock in ready:
            data = sock.recv(1 << 18)
            if not data:
                return
            heard = now
            # All of it, whatever the pipe takes at once.
            view = memoryview(data)
            while view:
                view = view[os.write(sink, view):]
        if silence and now - heard > silence:
            return


def show(sock, args, env, going):
    """Live video of an open app for the Mac at the other end, and its clicks and keys to that app.

    The video is the app's own command's, which has its permissions. It ends with the connection."""
    child = sp.Popen([str(tool()), *map(str, args)], env=env, stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.DEVNULL, bufsize=0)
    try:
        with contextlib.suppress(OSError, ValueError):
            tunnel(sock, child.stdout.fileno(), child.stdin.fileno(), going)
    finally:
        # It lets go of a button still held down, and ends, when its input closes. A full pipe would keep it waiting.
        child.stdout.close()
        with contextlib.suppress(OSError):
            child.stdin.close()
        try:
            child.wait(5)
        except sp.TimeoutExpired:
            child.kill()
            child.wait()


def view(peer, run, source, sink):
    """The other end of show, for the app here: video to sink, and clicks and keys from source."""
    with wire.connect(peer) as sock:
        wire.send(sock, action="watch", id=peer["id"], token=peer["token"], run=run, video=1)
        reply = wire.receive(sock)
        if "error" in reply:
            raise ValueError(str(reply["error"])[:300])
        if reply.get("video") != 1:
            raise ValueError("Update Mac Build Tools on the other Mac to see its apps.")
        with contextlib.suppress(OSError):
            # The other end speaks at least every two seconds.
            tunnel(sock, source, sink, silence=5)
