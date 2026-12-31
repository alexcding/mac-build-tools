"""Mac desktop controls, transported only through a running guest's virtio socket."""
import contextlib
import json
from pathlib import Path
import subprocess as sp
import threading

if __package__:
    from . import vm_probe as probe, vm_run as runner
else:
    import vm_probe as probe
    import vm_run as runner

X = dict(type="integer", minimum=0, maximum=1439)
Y = dict(type="integer", minimum=0, maximum=899)
POINT = dict(x=X, y=Y)
TOOLS = {}


def tool(name, description, fields, optional=()):
    schema = dict(type="object", properties=fields, additionalProperties=False,
                  required=[field for field in fields if field not in optional])
    TOOLS[name] = dict(name=name, description=description, inputSchema=schema)


tool("desktop_screenshot", "See the current guest Mac desktop. Starts the offline Mac on first use. "
     "The origin is the upper left of a 1440 × 900 picture.", {})
tool("desktop_click", "Click a point on the guest Mac desktop.", dict(
    **POINT, button=dict(type="string", enum=["left", "right", "double"])), optional=("button",))
tool("desktop_drag", "Drag with the left mouse button on the guest Mac.", dict(**POINT, endX=X, endY=Y))
tool("desktop_scroll", "Scroll at a guest point in pixels. Positive moves up, negative moves down.",
     dict(**POINT, delta=dict(type="integer", minimum=-5000, maximum=5000)))
tool("desktop_key", "Press a Mac key or chord, e.g. return, tab, escape, up, cmd+a, cmd+shift+g.",
     dict(key=dict(type="string", minLength=1, maxLength=48)))
tool("desktop_type", "Type up to 1024 characters into the focused guest control. "
     "For long text or multiline input use mode=paste (guest clipboard, requires Cmd+V).",
     dict(text=dict(type="string", minLength=1, maxLength=8192),
          mode=dict(type="string", enum=["keys", "paste"], default="keys")), optional=("mode",))


def validate(name, args):
    schema = TOOLS[name]["inputSchema"]
    fields = schema["properties"]
    if set(args) - fields.keys() or not set(schema["required"]).issubset(args):
        raise ValueError("Supply only the declared desktop arguments.")
    for key, value in args.items():
        field = fields[key]
        if field["type"] == "integer":
            valid = type(value) is int and field["minimum"] <= value <= field["maximum"]
        elif "enum" in field:
            valid = value in field["enum"]
        else:
            valid = isinstance(value, str) and field["minLength"] <= len(value) <= field["maxLength"]
        if not valid:
            raise ValueError(f"Invalid desktop argument {key}.")
    if name == "desktop_type" and args.get("mode", "keys") == "keys" and len(args["text"]) > 1024:
        raise ValueError("Use paste mode for more than 1024 characters.")


# Compile on demand in the VM. Neither the source tree nor the host
# executable has access to input or capture through this channel.
INSTALL = r'''
set -eu
test "$(/usr/sbin/sysctl -n kern.hv_vmm_present)" = 1
test "$(id -u)" != 0
umask 077
mkdir "$1/desktop"
cd "$1/desktop"
cat > GuestDesktop.swift
/usr/bin/xcrun swiftc -parse-as-library GuestDesktop.swift -o GuestDesktop
'''


def prepare(vm):
    source = Path(__file__).with_name("GuestDesktop.swift").read_bytes()
    sp.run([probe.TART, "exec", "-i", vm, "/bin/sh", "-c", INSTALL, "mc-desktop", runner.ROOT],
           input=source, check=True, timeout=150)


def bounded(args, data, *, limit, timeout):
    """Tests can replace the guest's helper, so never hold more of its output than the limit."""
    child = sp.Popen(args, stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.DEVNULL)
    late = threading.Event()

    def expire():
        late.set()
        child.kill()

    timer = threading.Timer(timeout, expire)
    timer.start()
    try:
        with contextlib.suppress(BrokenPipeError):
            child.stdin.write(data)
            child.stdin.close()
        output = child.stdout.read(limit + 1)
        if len(output) > limit:
            child.kill()
        child.wait()
    finally:
        timer.cancel()
        child.kill()
        child.stdout.close()
        child.wait()
    if late.is_set():
        raise sp.TimeoutExpired(args, timeout)
    return sp.CompletedProcess(args, child.returncode, output)


def perform(vm, action, arguments):
    request = json.dumps(dict(action=action, **arguments)).encode()
    result = bounded([probe.TART, "exec", "-i", vm, "/usr/bin/env", "TESTRELAY_VM=1",
                      runner.ROOT + "/desktop/GuestDesktop"], request, limit=4 << 20, timeout=30)
    if len(result.stdout) > 4 << 20:
        return "Invalid guest screenshot.", True
    if result.returncode:
        detail = result.stdout[:512].decode(errors="replace").strip()
        return detail or "Could not reach the guest desktop.", True
    if action == "desktop_screenshot":
        data = result.stdout
        if not data.startswith(b"\xff\xd8\xff") or not data.endswith(b"\xff\xd9"):
            return "Invalid guest screenshot.", True
        return data, False
    return "OK", False
