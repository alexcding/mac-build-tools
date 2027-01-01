"""Small, length-delimited messages over pinned TLS. No credentials in Bonjour."""
import base64
import contextlib
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import select
import socket
import ssl
import subprocess as sp
import tempfile
import time

BASE = Path.home() / "Library/Application Support/MacBuildTools/Network"
VERSION = 1
HEADER = 16384


def prepare(folder):
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if folder.is_symlink() or folder.stat().st_uid != os.getuid():
        raise ValueError("Use a private runner directory.")
    folder.chmod(0o700)


def save(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as out:
        json.dump(data, out)
    os.replace(out.name, path)


def load(path):
    return json.loads(path.read_text()) if path.exists() else {}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def send(sock, **fields):
    message = json.dumps(dict(fields, version=VERSION)).encode()
    if len(message) > HEADER:
        raise ValueError("Message too large.")
    sock.sendall(len(message).to_bytes(4, "big") + message)


def read(sock, size):
    buf = bytearray()
    while len(buf) < size:
        piece = sock.recv(size - len(buf))
        if not piece:
            raise ConnectionError("The other Mac disconnected.")
        buf.extend(piece)
    return bytes(buf)


def receive(sock):
    length = int.from_bytes(read(sock, 4), "big")
    if not 0 < length <= HEADER:
        raise ValueError("Invalid message size.")
    message = json.loads(read(sock, length))
    if not isinstance(message, dict) or message.get("version") != VERSION:
        raise ValueError("Unsupported Mac Build Tools version.")
    return message


def copy_in(sock, file, size, cancelled=lambda: False):
    deadline = time.monotonic() + 300
    while size:
        if cancelled() or time.monotonic() > deadline:
            raise InterruptedError("Transfer stopped.")
        block = sock.recv(min(size, 256 * 1024))
        if not block:
            raise ConnectionError("Incomplete transfer.")
        file.write(block)
        size -= len(block)


def copy_out(sock, file):
    file.seek(0)
    while True:
        block = file.read(256 * 1024)
        if not block:
            break
        sock.sendall(block)


def server_identity(folder):
    cert = folder / "identity.pem"
    if not cert.exists():
        with tempfile.TemporaryDirectory(dir=folder) as stage:
            key, public = Path(stage) / "key", Path(stage) / "public"
            sp.run(["/usr/bin/openssl", "req", "-newkey", "rsa:3072", "-x509", "-nodes", "-days", "3650",
                    "-subj", "/CN=MacBuildTools", "-keyout", key, "-out", public],
                   check=True, timeout=20, capture_output=True, env={"PATH": "/usr/bin:/bin"})
            public.write_bytes(public.read_bytes() + key.read_bytes())
            public.chmod(0o600)
            os.replace(public, cert)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert)
    end = "-----END CERTIFICATE-----"
    public = cert.read_text().split(end)[0] + end
    return context, digest(ssl.PEM_cert_to_DER_cert(public))


def invitation(peer):
    return "mc1." + base64.urlsafe_b64encode(json.dumps(peer).encode()).decode()


def invited(text):
    try:
        if not text.startswith("mc1.") or len(text) > 2048:
            raise ValueError
        peer = json.loads(base64.b64decode(text[4:], altchars=b"-_", validate=True))
        if (not re.fullmatch("[a-f0-9]{64}", peer["pin"])
                or not re.fullmatch("[a-f0-9]{64}", peer["secret"])
                or not re.fullmatch("[a-zA-Z0-9.-]{1,253}", peer["host"])
                or type(peer["port"]) is not int or not 0 < peer["port"] <= 65535):
            raise ValueError
        return peer
    except (TypeError, KeyError, ValueError) as error:
        raise ValueError("Paste the complete invitation from the runner.") from error


def reach(host, port, patience=6):
    """The first address of the other Mac that answers. It can have several, as one on Wi-Fi and a cable has, and one that is gone never says so,
    so the next is tried beside it. A host listens on IPv4 alone: asked on IPv6 first, it took a second to refuse each."""
    places = sorted({place[0::4] for place in socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)}, key=lambda place: place[0] != socket.AF_INET)
    going, problem, deadline = [], None, time.monotonic() + patience
    try:
        while (places or going) and time.monotonic() < deadline:
            if places:
                family, address = places.pop(0)
                tcp = socket.socket(family, socket.SOCK_STREAM)
                tcp.setblocking(False)
                going.append(tcp)
                code = tcp.connect_ex(address)
                if code not in (0, errno.EINPROGRESS):
                    going.remove(tcp)
                    tcp.close()
                    # What the address it listens on says is what there is to tell.
                    problem = problem or OSError(code, os.strerror(code))
                    continue
            until = min(deadline, time.monotonic() + 0.25) if places else deadline
            while going and (ready := select.select([], going, [], max(0, until - time.monotonic()))[1]):
                for tcp in ready:
                    code = tcp.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
                    going.remove(tcp)
                    if not code:
                        tcp.settimeout(12)
                        return tcp
                    tcp.close()
                    problem = problem or OSError(code, os.strerror(code))
        raise problem or TimeoutError("The other Mac does not answer. Check that it is on and awake.")
    finally:
        for tcp in going:
            tcp.close()


@contextlib.contextmanager
def connect(peer):
    # The trust anchor is the complete certificate digest in the private
    # invitation. Never send a credential or source before checking that pin.
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    try:
        tcp = reach(peer["host"], peer["port"])
    except OSError as error:
        if error.errno == errno.EHOSTUNREACH:
            # What macOS answers an app without its Local Network permission, too.
            raise ConnectionError("Can’t reach the other Mac. Check that it is on, and that Mac Build Tools is allowed in System Settings → "
                                  "Privacy & Security → Local Network.") from error
        raise
    with tcp:
        with context.wrap_socket(tcp) as sock:
            if not secrets.compare_digest(digest(sock.getpeercert(True)), peer["pin"]):
                raise ValueError("Runner identity changed. Nothing was sent.")
            yield sock
