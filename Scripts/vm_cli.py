#!/usr/bin/python3 -IB
"""Manage the optional VM tools or run one test command in a fresh macOS guest."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess as sp
import sys
import tarfile
import threading

if __package__:
    from . import runtime_image, vm_run, vm_setup
else:
    # Isolated Python excludes the worktree, PYTHONPATH and user site packages.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import runtime_image
    import vm_run
    import vm_setup


def supervise(args):
    """The backend kills the whole CLI process group on cancellation.

    A private child owns the guest and the mount. Losing the sole writer on
    the pipe asks that child to unwind even if the caller died by SIGKILL.
    """
    reader, writer = os.pipe()
    try:
        child = sp.Popen([sys.executable, "-I", "-B", __file__, "_worker", str(reader), *args],
                         pass_fds=(reader,), start_new_session=True,
                         stdin=None if args[:1] == ["agent"] else sp.DEVNULL)
    finally:
        os.close(reader)
    try:
        return child.wait()
    finally:
        os.close(writer)
        child.wait()


def watch(fd):
    try:
        os.read(fd, 1)
    finally:
        os.close(fd)
        os.kill(os.getpid(), signal.SIGTERM)


def install(args):
    # Setup is machine-wide for this user, even between different clients.
    directory = vm_setup.tools().parent
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    with os.fdopen(os.open(directory / "setup.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW,
                           0o600), "r+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError("Another VM installation is already in progress.")
        lock.truncate(0)
        try:
            if args.action == "install-tart":
                vm_setup.install_tart()
            elif args.action == "install-runtime":
                folder = vm_setup.default_image()
                vm_setup.configure_tart()
                vm_setup.inspect_image(folder)
                runtime_image.install(folder, args.platform, args.bundle)
            else:
                vm_setup.install_template(lock)
        finally:
            lock.truncate(0)


def main(argv):
    parser = argparse.ArgumentParser(prog="mbt vm", description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    status = commands.add_parser("status", help="Check installed tools and template without starting a VM.")
    status.add_argument("--require-ready", action="store_true", help="Exit with an error when setup is incomplete.")
    status.add_argument("--image", type=Path, help="Check a specific template.")
    commands.add_parser("folder", help="Show or choose where VM images are kept.").add_argument("folder", type=Path, nargs="?")
    commands.add_parser("images", help="List the VM images on this Mac.")
    commands.add_parser("add-image", help="Clone a shut-down Tart VM folder into the image list.").add_argument("folder", type=Path)
    commands.add_parser("use-image", help="Use an image for macOS tests.").add_argument("name")
    commands.add_parser("install-tart", help="Install the pinned Tart release privately for this user.")
    commands.add_parser("install-template", help="Download 70.3 GB and prepare the trimmed Xcode 27.3 base.")
    runtime = commands.add_parser("install-runtime", help="Download an Apple runtime inside a new setup VM.")
    runtime.add_argument("--platform", choices=vm_setup.image.RUNTIME_PLATFORMS, default="iOS")
    runtime.add_argument("--from", dest="bundle", type=Path, help="Install an existing Xcode .exportedBundle offline.")
    agent = commands.add_parser("agent", help="Serve only an isolated desktop to one MCP client over stdio.")
    agent.add_argument("--root", required=True, type=Path, help="Trusted Git project to snapshot on first use.")
    agent.add_argument("--image", type=Path, help="Read-only .nosync template.")
    agent.add_argument("--window", action="store_true", help="Show the guest desktop while the agent works.")
    run = commands.add_parser("run", help="Run a command in a disposable copy of the read-only base.")
    run.add_argument("--image", type=Path, help="Read-only .nosync folder. Defaults to the image chosen for macOS tests.")
    run.add_argument("--window", action="store_true", help="Show this VM while the test runs.")
    run.add_argument("--memory-gib", type=int, choices=range(4, 17), metavar="GiB",
                     help="Override the assigned guest memory for this run only (4–16 GiB).")
    run.add_argument("--products", type=Path, help="Send .xctestproducts instead of a Git checkout.")
    run.add_argument("--timeout", type=int, default=600, help="Guest command timeout in seconds.")
    run.add_argument("--report", action="store_true", help=argparse.SUPPRESS)
    run.add_argument("command", nargs=argparse.REMAINDER, help="-- command and arguments, or xcodebuild options with --products")
    worker = argv[:1] == ["_worker"]
    if worker:
        threading.Thread(target=watch, args=(int(argv[1]),), daemon=True).start()
        argv = argv[2:]
    args = parser.parse_args(argv)
    if args.action == "status":
        state = vm_setup.status(args.image)
        print(json.dumps(state))
        if args.require_ready and not (state["supported"] and state["tart"] and state["templateBytes"]):
            raise ValueError(state["issue"] or "Install Tart and the read-only template before running VM tests.")
        return 0
    if args.action == "folder":
        chosen = vm_setup.choose_library(args.folder) if args.folder else vm_setup.library()
        print(chosen or "No folder is chosen for VM images.")
        return 0
    if args.action == "images":
        print(json.dumps(vm_setup.images()))
        return 0
    if args.action == "add-image":
        print(vm_setup.add_image(args.folder))
        return 0
    if args.action == "use-image":
        vm_setup.select_image(args.name)
        return 0
    if not worker:
        return supervise(argv)
    if args.action == "agent":
        if __package__:
            from . import vm_agent
        else:
            import vm_agent
        return vm_agent.serve(args.root, args.image, args.window)
    if args.action != "run":
        install(args)
        return 0
    if args.timeout < 1:
        parser.error("The test timeout must be positive.")
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    code = vm_run.run(args.image or vm_setup.selected_image(), command, products=args.products,
                      window=args.window, timeout=args.timeout, memory_gib=args.memory_gib)
    if args.report:
        # Only a completed guest command returns a report to the caller.
        print(f"\n{code}", flush=True)
        return 0
    return code


if __name__ == "__main__":
    os.umask(0o077)
    os.environ.update(TART_NO_AUTO_PRUNE="1", TART_NO_TELEMETRY="1")
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.default_int_handler)
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        sys.exit(130)
    except sp.TimeoutExpired:
        sys.exit("VM command timed out.")
    except sp.CalledProcessError as error:
        sys.exit(f"VM operation failed ({Path(error.cmd[0]).name} exited {error.returncode}).")
    except (OSError, RuntimeError, ValueError, tarfile.TarError) as error:
        sys.exit(str(error))
