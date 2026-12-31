"""One MCP client, one offline Mac. The agent has no tool that runs on the host."""
import base64
import contextlib
import json
import os
import queue
import signal
import subprocess as sp
import sys
import tempfile
import threading
import time

if __package__:
    from . import guest_ui, vm_probe as probe, vm_run as runner, vm_setup as setup
else:
    import guest_ui
    import vm_probe as probe
    import vm_run as runner
    import vm_setup as setup

IDLE_SECONDS = 300
VERSIONS = ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25")
TOOLS = [
    {"name": "desktop_status", "description": "Check the current VM without starting it."},
    {"name": "desktop_run", "description":
        "Run argv inside this agent's offline Mac. The first call snapshots the project. "
        "Files and GUI apps persist between calls. Each command starts in the guest project. "
        "Returns the last 64 KiB. Discard the VM when done. Idle desktops expire after five minutes."},
    {"name": "desktop_discard", "description":
        "Discard this VM and all its writes. The next run starts from a fresh project snapshot."},
]
for tool in TOOLS:
    fields = {}
    if tool["name"] == "desktop_run":
        fields = {"argv": {"type": "array", "minItems": 1, "items": {"type": "string"}}}
    tool["inputSchema"] = {"type": "object", "additionalProperties": False,
                           "properties": fields, "required": list(fields)}
TOOLS.extend(guest_ui.TOOLS.values())

# Command strings, including shell expansions, are never evaluated on the host.
# Bound output inside the guest before it crosses the virtio socket.
EXECUTE = r'''
set -eu
test "$(/usr/sbin/sysctl -n kern.hv_vmm_present)" = 1
test "$(id -u)" != 0
umask 077
cd "$1/worktree"
shift
export MBT_VM=1
{
    code=0
    "$@" </dev/null 2>&1 || code=$?
    printf '\n%d\n' "$code"
} | /usr/bin/tail -c 65536
'''


class Desktop:
    def __init__(self, root, folder, window):
        # With none named, the one chosen for macOS tests is looked up when it is first used.
        self.root, self.folder, self.window = root, folder, window
        self.name = None
        self.expires = None
        self.ui_ready = False
        self.session = contextlib.ExitStack()

    def discard(self):
        self.name = None
        self.expires = None
        self.ui_ready = False
        self.session.close()

    def start(self):
        self.folder = self.folder or setup.selected_image()
        setup.configure_tart()
        setup.inspect_image(self.folder)
        with contextlib.ExitStack() as boot:
            boot.enter_context(probe.vm_slot(True))
            with tempfile.TemporaryFile() as stream:
                runner.pack_source(stream, self.root)
                name = boot.enter_context(runner.desktop(self.folder, window=self.window))
                if runner.run_guest(name, stream, ["/usr/bin/true"], "", 120) != 0:
                    raise RuntimeError("Could not unpack the project in the guest.")
            self.session = boot.pop_all()
            self.name = name

    def call(self, tool, args):
        if tool == "desktop_status" and not args:
            return json.dumps(dict(template=self.folder.name if self.folder else None, active=bool(self.name),
                                   session=self.name, window=self.window, offline=True)), False
        if tool == "desktop_discard" and not args:
            self.discard()
            return "Desktop discarded.", False
        if isinstance(tool, str) and tool in guest_ui.TOOLS:
            guest_ui.validate(tool, args)
            if not self.name and tool != "desktop_screenshot":
                raise ValueError("Start with a guest screenshot. No desktop is active.")
            if not self.name:
                self.start()
            try:
                if not self.ui_ready:
                    guest_ui.prepare(self.name)
                    self.ui_ready = True
                result = guest_ui.perform(self.name, tool, args)
                self.expires = time.monotonic() + IDLE_SECONDS
                return result
            except BaseException:
                self.discard()
                raise
        argv = args.get("argv")
        if (tool != "desktop_run" or set(args) != {"argv"} or not isinstance(argv, list) or
                not argv or not all(isinstance(a, str) and "\0" not in a for a in argv) or not argv[0]):
            raise ValueError("Expected a desktop tool and its declared arguments.")
        if not self.name:
            self.start()
        try:
            data = sp.check_output([probe.TART, "exec", self.name, "/bin/sh", "-c", EXECUTE,
                                    "mc-agent", runner.ROOT, *argv], timeout=600)
            output, sep, status = data.rstrip(b"\n").rpartition(b"\n")
            if not sep or not status.isdigit() or not 0 <= int(status) <= 255:
                raise RuntimeError("The guest did not return an exit status.")
            self.expires = time.monotonic() + IDLE_SECONDS
            return f"{self.name} • Exit {int(status)}\n" + output.decode(errors="replace"), int(status) != 0
        except BaseException:
            self.discard()
            raise


def response(desktop, request):
    reply = {"jsonrpc": "2.0", "id": request.get("id")}
    if "id" not in request:
        return None
    method = request.get("method")
    params = request.get("params", {})
    if not isinstance(params, dict):
        reply["error"] = {"code": -32602, "message": "Invalid parameters."}
    elif method == "initialize":
        version = params.get("protocolVersion")
        reply["result"] = {"protocolVersion": version if version in VERSIONS else VERSIONS[-1],
                           "serverInfo": {"name": "Mac Build Tools VM", "version": "0.3.0"},
                           "capabilities": {"tools": {"listChanged": False}}}
    elif method == "ping":
        reply["result"] = {}
    elif method == "tools/list":
        reply["result"] = {"tools": TOOLS}
    elif method == "tools/call":
        args = params.get("arguments", {})
        try:
            if not isinstance(args, dict):
                raise ValueError("Invalid tool arguments.")
            message, failed = desktop.call(params.get("name"), args)
        except sp.SubprocessError:
            message, failed = "VM operation failed or timed out. No local retry.", True
        except (OSError, RuntimeError, ValueError) as error:
            message, failed = str(error), True
        if isinstance(message, bytes):
            content = {"type": "image", "mimeType": "image/jpeg", "data": base64.b64encode(message).decode()}
        else:
            content = {"type": "text", "text": message}
        reply["result"] = {"content": [content], "isError": failed}
    else:
        reply["error"] = {"code": -32601, "message": "Method not found."}
    return reply


def read_client(fd, inbox, finished):
    """An MCP disconnect can arrive during a long guest boot or a queue wait."""
    try:
        while True:
            data = os.read(fd, 65536)
            if not data:
                break
            inbox.put(data)
    finally:
        os.close(fd)
        inbox.put(None)
        # Let the main loop finish small requests piped in as a batch. If it
        # is still waiting on a VM, interrupt it so its ExitStack unwinds.
        if not finished.wait(2):
            os.kill(os.getpid(), signal.SIGTERM)


def serve(root, folder, window):
    desktop = Desktop(root, folder, window)
    # Keep stdout exclusively for the transport. Neither Tart nor a child
    # command can consume the client's requests or produce JSON-RPC frames.
    with os.fdopen(os.dup(1), "wb") as replies, \
            open(os.devnull, "rb") as null, contextlib.ExitStack() as cleanup:
        inbox = queue.Queue(maxsize=16)
        finished = threading.Event()
        cleanup.callback(desktop.discard)
        cleanup.callback(finished.set)
        source = os.dup(0)
        os.dup2(null.fileno(), 0)
        os.dup2(sys.stderr.fileno(), 1)
        threading.Thread(target=read_client, args=(source, inbox, finished), daemon=True).start()
        buffer = bytearray()
        while True:
            # MCP pings and status checks must not hold the memory slot.
            delay = desktop.expires - time.monotonic() if desktop.expires is not None else None
            if delay is not None and delay <= 0:
                desktop.discard()
                continue
            try:
                data = inbox.get(timeout=delay)
            except queue.Empty:
                desktop.discard()
                continue
            if not data:
                return 0
            buffer.extend(data)
            if len(buffer) > 1 << 20:
                raise ValueError("MCP request too large.")
            while b"\n" in buffer:
                line, _, buffer = buffer.partition(b"\n")
                try:
                    request = json.loads(line)
                    if not isinstance(request, dict):
                        raise ValueError()
                except (ValueError, RecursionError):
                    reply = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error."}}
                else:
                    reply = response(desktop, request)
                if reply is not None:
                    replies.write(json.dumps(reply).encode() + b"\n")
                    replies.flush()
