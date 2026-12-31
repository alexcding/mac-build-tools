#!/usr/bin/env python3
"""Run DesktopProbe's macOS UI test only in a disposable Tart VM."""

import argparse
import contextlib
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import socket
import subprocess as sp
import sys
import tarfile
import tempfile
import threading
import time
import uuid

if __package__:
    from .prepare_image import clone_file, disk_name, regular, runtime_info
else:
    from prepare_image import clone_file, disk_name, regular, runtime_info

ROOT = Path(__file__).resolve().parents[1]
PRODUCTS = "DesktopProbe.xctestproducts"
RESULT = "DesktopProbe.xcresult"
DESTINATION = "platform=macOS,arch=arm64"
TART = "tart"
PROBE_SOURCES = (
    "App/Probe.swift",
    "UITests/ProbeTests.swift",
    "DesktopProbe.xcodeproj/project.pbxproj",
    "DesktopProbe.xcodeproj/xcshareddata/xcschemes/DesktopProbe.xcscheme",
)


@contextlib.contextmanager
def vm_slot(low_memory):
    # Share one lock across checkouts. A queued job has no build, clone or
    # staged Xcode yet. Closing the descriptor also releases a canceled job.
    directory = Path.home() / "Library/Caches/com.alexcding.macbuildtools"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW
    with os.fdopen(os.open(directory / "vm-probe.lock", flags, 0o600), "r+b") as lock:
        mode = fcntl.LOCK_EX if low_memory else fcntl.LOCK_SH
        try:
            fcntl.flock(lock, mode | fcntl.LOCK_NB)
        except BlockingIOError:
            print("Waiting for another Mac Build Tools VM probe to finish", flush=True)
            fcntl.flock(lock, mode)
        yield


def vm_free():
    """Whether vm_slot(True) could start now."""
    directory = Path.home() / "Library/Caches/com.alexcding.macbuildtools"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    with os.fdopen(os.open(directory / "vm-probe.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        return True


def probe_root():
    return ROOT / "Probe" if (ROOT / "Probe").is_dir() else ROOT / "Examples/Probe"


def build(directory):
    products = directory / PRODUCTS
    with tempfile.TemporaryDirectory(dir=directory) as derived:
        sp.run(["/usr/bin/xcodebuild", "build-for-testing", "-quiet", "-project",
                probe_root() / "DesktopProbe.xcodeproj", "-scheme", "DesktopProbe",
                "-destination", DESTINATION, "-derivedDataPath", derived,
                "-testProductsPath", products,
                "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) MBT_VM_PROBE"],
               check=True)
    print(f"Built {products}", flush=True)


def require_local_base(base):
    if not base or base.startswith("-") or "/" in base:
        raise ValueError("Choose a local Tart VM name. Remote images are never pulled here.")
    names = sp.check_output([TART, "list", "--source", "local", "--quiet"], text=True)
    if base not in names.splitlines():
        raise ValueError(f"No local Tart VM named {base!r}. Prepare the macOS base first.")
    info = json.loads(sp.check_output([TART, "get", base, "--format", "json"]))
    if info.get("OS") != "darwin" or info.get("State") != "stopped":
        raise ValueError("The base must be a stopped macOS VM.")


@contextlib.contextmanager
def local_image(folder, *, new_layer=None):
    """Stage a read-only library image in a temporary Tart home on the same APFS volume."""
    if folder.is_symlink() or not folder.is_dir():
        raise ValueError("Choose a local, standalone VM folder.")
    with tempfile.TemporaryDirectory(prefix="mc-test-") as home, contextlib.ExitStack() as mounts:
        base = Path(home) / "vms" / "image"
        base.mkdir(mode=0o700, parents=True)
        with regular(folder / "config.json") as metadata:
            fcntl.lockf(metadata, fcntl.LOCK_SH | fcntl.LOCK_NB)
            if any(os.path.lexists(folder / name) for name in ("state.vzvmsave", "overlay.asif")):
                raise ValueError("Suspended and layered VMs are unsupported.")
            clone_file(metadata, base / "config.json", 0o600)
            disk = disk_name(folder)
            runtime = runtime_info(folder)
            if new_layer is not None and (runtime or disk != "disk.dmg"):
                raise ValueError("Prepare each simulator from the original compressed template.")
            for name in (disk, "nvram.bin"):
                with regular(folder / name) as stream:
                    clone_file(stream, base / name, 0o400 if name == "disk.dmg" else 0o600)
        if disk == "disk.dmg":
            if __package__:
                from .compact_image import mounted_disk
            else:
                from compact_image import mounted_disk
            # Even with a read-only ASIF base, Tart updates the content file's
            # access time. Give each mount a disposable Disk Utility shadow
            # for that metadata. Stacked guest disk writes go to overlay.asif.
            stacked = runtime is not None or new_layer is not None
            disk = mounts.enter_context(mounted_disk(base / "disk.dmg", writable=True))
            if stacked:
                if __package__:
                    from .runtime_image import stage
                else:
                    from runtime_image import stage
                stage(folder, base, disk, new_layer)
            else:
                (base / "disk.img").symlink_to(disk)
        previous = os.environ.get("TART_HOME")
        os.environ["TART_HOME"] = home
        try:
            yield base.name
        finally:
            if previous is None:
                os.environ.pop("TART_HOME", None)
            else:
                os.environ["TART_HOME"] = previous


@contextlib.contextmanager
def offline_network():
    """Drop guest frames locally. This socket has no network route or reply path."""
    nic, sink = socket.socketpair(type=socket.SOCK_DGRAM)
    with nic, sink:
        # On macOS even a handful of DHCP packets can fill an unread
        # datagram socket. Drain it without responding or forwarding.
        sink.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 256 * 1024)

        def drain():
            while sink.recv(1):  # the rest of each datagram is discarded
                pass

        reader = threading.Thread(target=drain, daemon=True)
        reader.start()
        try:
            yield nic.fileno()
        finally:
            sink.shutdown(socket.SHUT_RD)
            reader.join()


@contextlib.contextmanager
def guest(base, share=None, *, window=False, cpus=2, display=None, memory_gib=4, download_runtime=False):
    if type(memory_gib) is not int or not 4 <= memory_gib <= 16:
        raise ValueError("Choose between 4 and 16 GiB of VM memory.")
    if download_runtime and (share is not None or window):
        raise ValueError("Runtime downloads use a dedicated setup VM without a share or interactive desktop.")
    name = "mc-probe-" + uuid.uuid4().hex
    sp.run([TART, "clone", base, name], check=True)
    try:
        settings = [TART, "set", name, "--cpu", str(cpus), "--memory", str(memory_gib * 1024)]
        if display:
            settings += ["--display", display]
        sp.run(settings, check=True)
        # The guest NIC terminates at a private, unbridged socket. Tart exec
        # uses virtio sockets, so no host network or SSH login is needed.
        with (contextlib.nullcontext() if download_runtime else offline_network()) as nic:
            cmd = [TART, "run", name, "--graphics" if window else "--no-graphics",
                   "--no-clipboard", "--no-audio", "--no-usb-accessories"]
            if nic is not None:
                cmd += ["--net-fd", str(nic)]
            if share:
                if ":" in str(share):
                    raise ValueError("Tart share paths cannot contain a colon")
                cmd += ["--dir", f"Developer:{share}:ro"]
            print(f"Starting {name} with {memory_gib} GiB and {cpus} CPUs", flush=True)
            vm = sp.Popen(cmd, pass_fds=() if nic is None else (nic,), stdin=sp.DEVNULL)
            try:
                # An aggressively compressed archive can take several minutes
                # to cold-boot. Keep the shorter timeout for ordinary Tart VMs.
                home = os.environ.get("TART_HOME")
                compressed = home and (Path(home) / "vms" / base / "disk.dmg").is_file()
                wait_for_desktop(vm, name, timeout=420 if compressed else 150)
                yield name
            finally:
                if vm.poll() is None:
                    vm.send_signal(signal.SIGINT)
                    try:
                        vm.wait(timeout=15)
                    except sp.TimeoutExpired:
                        vm.kill()
                        vm.wait()
    finally:
        sp.run([TART, "delete", name], check=True)


def wait_for_desktop(vm, name, *, timeout=150):
    deadline = time.monotonic() + timeout
    ready = '''test "$(id -u)" != 0 && test "$(stat -f %u /dev/console)" = "$(id -u)" &&
               pgrep -x -u "$(id -u)" Dock >/dev/null'''
    while time.monotonic() < deadline:
        if vm.poll() is not None:
            raise RuntimeError("The test VM exited before login.")
        try:
            if sp.run([TART, "exec", name, "/bin/sh", "-c", ready],
                      timeout=5, capture_output=True).returncode == 0:
                return
        except sp.TimeoutExpired:
            pass
        time.sleep(2)
    raise RuntimeError("No guest desktop. Check automatic login and the Tart Guest Agent.")


def pack_sources(stream):
    """Send only the four files required by the macOS probe. Exclude user settings."""
    root = probe_root()
    with tarfile.open(fileobj=stream, mode="w:gz") as archive:
        for name in PROBE_SOURCES:
            path = root / name
            if path.resolve() != path:
                raise ValueError(f"Unexpected link in {name}")
            with regular(path) as source:
                item = tarfile.TarInfo(name)
                item.size = os.fstat(source.fileno()).st_size
                archive.addfile(item, source)


# stdin is the build archive or the allowlisted sample sources. Nothing is mounted.
RUN_TEST = r'''
set -eu
test "$(/usr/sbin/sysctl -n kern.hv_vmm_present)" = 1 || exit 70
umask 077
mkdir /private/tmp/macbuildtools-probe
cd /private/tmp/macbuildtools-probe
/usr/bin/tar -xzf -
if [ "$2" = shared ]; then
    export DEVELOPER_DIR="/Volumes/My Shared Files/Developer/Xcode.app/Contents/Developer"
    test -d "$DEVELOPER_DIR" || { echo "Xcode share missing" >&2; exit 1; }
fi
version=$(/usr/bin/xcodebuild -version)
echo "Guest $(sw_vers -productVersion), $version"
if [ "$2" != source ] && [ "$version" != "$1" ]; then
    echo "Guest and host Xcode versions differ" >&2
    exit 1
fi
/usr/bin/xcodebuild -checkFirstLaunchStatus || {
    echo "Finish Xcode setup in the base VM first." >&2
    exit 1
}
if [ "$2" = source ]; then
    set -- test -project DesktopProbe.xcodeproj -scheme DesktopProbe \
        -derivedDataPath "$PWD/Derived" 'CODE_SIGN_IDENTITY=-' 'DEVELOPMENT_TEAM=' \
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) MBT_VM_PROBE'
else
    set -- test-without-building -testProductsPath "$PWD/DesktopProbe.xctestproducts"
fi
/usr/bin/xcodebuild "$@" \
    -destination platform=macOS,arch=arm64 -parallel-testing-enabled NO \
    -resultBundlePath "$PWD/DesktopProbe.xcresult"
'''


def receive_result(name, directory, *, result=RESULT, source="/private/tmp/macbuildtools-probe"):
    # Recreate only ordinary result files in a fresh folder. Never unpack a
    # guest-provided symlink, device, absolute path or parent traversal.
    with tempfile.TemporaryFile() as stream:
        sp.run([TART, "exec", name, "/usr/bin/env", "COPYFILE_DISABLE=1",
                "/usr/bin/tar", "-czf", "-", "-C", source, result],
               stdout=stream, check=True, timeout=60)
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r:gz") as archive:
            unpack_result(archive, directory, result)
    print(f"Result {directory / result}", flush=True)


def unpack_result(archive, directory, result=RESULT):
    remaining = 128 * 1024 * 1024
    for index, member in enumerate(archive):
        path = Path(member.name)
        remaining -= member.size
        if (index >= 50000 or not path.parts or path.parts[0] != result or ".." in path.parts or
                not (member.isdir() or member.isfile()) or remaining < 0):
            raise ValueError("Invalid test result archive")
        target = directory / path
        if member.isdir():
            target.mkdir(parents=True, exist_ok=True)
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.extractfile(member) as source, target.open("xb") as output:
                shutil.copyfileobj(source, output)


def run_test(name, directory, shared, *, build_in_guest=False):
    with tempfile.TemporaryFile() as stream:
        if build_in_guest:
            version, mode = "", "source"
            pack_sources(stream)
        else:
            mode = "shared" if shared else "installed"
            version = sp.check_output(["/usr/bin/xcodebuild", "-version"], text=True).strip()
            sp.run(["/usr/bin/tar", "-czf", "-", "-C", directory, PRODUCTS],
                   env=dict(os.environ, COPYFILE_DISABLE="1"), stdout=stream, check=True)
        stream.seek(0)
        test = sp.run([TART, "exec", "-i", name, "/bin/sh", "-c", RUN_TEST, "probe",
                       version, mode], stdin=stream, timeout=300)
    # Keep the diagnostics for failed assertions too.
    try:
        receive_result(name, directory)
    except sp.CalledProcessError:
        if test.returncode:
            raise RuntimeError(f"Guest command failed ({test.returncode}) before returning a result.")
        raise
    test.check_returncode()
    summary = json.loads(sp.check_output(["/usr/bin/xcrun", "xcresulttool", "get", "test-results",
                                          "summary", "--path", directory / RESULT]))
    if summary.get("passedTests") != 1 or summary.get("failedTests") != 0:
        raise RuntimeError("Could not confirm exactly one passing UI test.")
    print("DesktopProbe passed in the guest.")


def measure(low_memory):
    # Compile separately so the app and its deployment target stay unchanged.
    with tempfile.TemporaryDirectory(prefix="vm-measure.", dir=ROOT / ".build") as work:
        binary = Path(work) / "vm-overhead"
        entitlements = Path(work) / "vm.plist"
        entitlements.write_bytes(plistlib.dumps({"com.apple.security.virtualization": True}))
        sp.run(["/usr/bin/swiftc", "-parse-as-library", "-target", "arm64-apple-macosx27.0",
                ROOT / "Scripts/VMOverhead.swift", "-o", binary], check=True)
        sp.run(["/usr/bin/codesign", "--force", "--sign", "-", "--entitlements",
                entitlements, binary], check=True)
        command = [binary, "--low-memory"] if low_memory else [binary]
        sp.run(command, cwd=work, check=True, timeout=90)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--build-only", action="store_true", help="Export the VM-only test products")
    choice.add_argument("--measure", action="store_true",
                        help="Measure two blank virtual Macs with a shared disk (macOS 27+)")
    choice.add_argument("--base", help="Stopped local macOS Tart base with a logged-in test desktop")
    choice.add_argument("--image", type=Path, help="Stopped Tart VM folder in the Mac Build Tools library")
    parser.add_argument("--window", action="store_true",
                        help="Show the disposable Mac in Tart while the UI test runs")
    toolchain = parser.add_mutually_exclusive_group()
    toolchain.add_argument("--share-xcode", action="store_true", help="Stage host Xcode read-only")
    toolchain.add_argument("--build-in-guest", action="store_true",
                           help="Compile and sign the macOS sample locally inside the VM")
    parser.add_argument("--low-memory", action="store_true",
                        help="Run this probe alone and queue overlapping VM probes")
    args = parser.parse_args()
    if (args.window or args.share_xcode or args.build_in_guest) and args.base is None and args.image is None:
        parser.error("--window, --share-xcode and --build-in-guest require --base or --image")
    if args.build_only and args.low_memory:
        parser.error("--low-memory requires --base, --image or --measure")
    with contextlib.nullcontext() if args.build_only else vm_slot(args.low_memory):
        with local_image(args.image) if args.image is not None else contextlib.nullcontext(args.base) as base:
            execute(args, base)


def execute(args, base):
    (ROOT / ".build").mkdir(exist_ok=True)
    if args.measure:
        return measure(args.low_memory)
    if base is not None:
        os.environ["TART_NO_AUTO_PRUNE"] = "1"
        require_local_base(base)
    directory = Path(tempfile.mkdtemp(prefix="vm-probe.", dir=ROOT / ".build"))
    if not args.build_in_guest:
        build(directory)
    if args.build_only:
        return
    with tempfile.TemporaryDirectory(dir=directory) as stage:
        share = None
        if args.share_xcode:
            share = Path(stage)
            xcode = Path(sp.check_output(["/usr/bin/xcode-select", "-p"], text=True).strip()).parents[1]
            if xcode.suffix != ".app":
                raise ValueError("Select a full Xcode installation first")
            print("Staging a read-only copy of Xcode", flush=True)
            sp.run(["/bin/cp", "-cR", xcode, share / "Xcode.app"], check=True)
            receipt = share / "Xcode.app/Contents/_MASReceipt"
            if receipt.is_dir():
                shutil.rmtree(receipt)
        with guest(base, share, window=args.window) as name:
            run_test(name, directory, args.share_xcode, build_in_guest=args.build_in_guest)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, sp.SubprocessError, tarfile.TarError) as error:
        sys.exit(str(error))
