"""One trusted native Xcode job. The installed toolchain is shared."""
import contextlib
import gzip
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import sys
import subprocess as sp
import tarfile
import tempfile
import time

import runner_locations as locations

MAX_PROJECT = 512 << 20
MAX_RESULT = 128 << 20
MAX_LOG = 8 << 20
RESULT = "Tests.xcresult"
# A run has a home of its own, where no certificate's key can be used, so Mac apps are signed to run locally.
SIGNING = ["CODE_SIGN_STYLE=Manual", "CODE_SIGN_IDENTITY=-", "DEVELOPMENT_TEAM=", "PROVISIONING_PROFILE_SPECIFIER="]


class TooLarge(ValueError):
    pass


class LimitedFile:
    def __init__(self, file, cap):
        self.file, self.cap = file, cap

    def write(self, data):
        if self.file.tell() + len(data) > self.cap:
            raise TooLarge("Transfer too large.")
        return self.file.write(data)


def unpack(stream, folder, *, result=False):
    """Reject special files, links outside the source tree and all links in results."""
    cap = (MAX_RESULT + (32 << 20)) if result else 2 << 30
    stream.seek(0)
    # Bound the entire expanded archive, including PAX headers and padding.
    with gzip.GzipFile(fileobj=stream, mode="rb") as data, tempfile.TemporaryFile(dir=folder) as raw:
        shutil.copyfileobj(data, LimitedFile(raw, cap), 1024 * 1024)
        raw.seek(0)
        links = []
        count = 0
        with tarfile.open(fileobj=raw, mode="r:") as archive:
            for i, item in enumerate(archive):
                path = Path(item.name)
                if (i >= 100000 or not path.parts or path.is_absolute() or ".." in path.parts
                        or item.size < 0 or item.sparse is not None or item.size > cap
                        or (result and path.parts[0] != RESULT)):
                    raise ValueError("Invalid archive entry.")
                target = folder / path
                target.parent.mkdir(parents=True, exist_ok=True)
                if item.isdir():
                    target.mkdir(exist_ok=True)
                elif item.isfile() and (not result or len(path.parts) > 1):
                    with archive.extractfile(item) as src, target.open("xb") as out:
                        shutil.copyfileobj(src, out, 1024 * 1024)
                    target.chmod(0o700 if item.mode & 0o111 else 0o600)
                    count += 1
                elif not result and item.issym() and not os.path.isabs(item.linkname):
                    links.append((target, item.linkname))
                else:
                    raise ValueError("Unsupported archive entry.")
        if count == 0:
            raise ValueError("Empty transfer.")
        # No writes through a symlink, even if a later link changes the chain.
        for target, link in links:
            if target.parent.resolve() != target.parent or target.is_dir():
                raise ValueError("Linked directory in project.")
            target.symlink_to(link)
        for target, _ in links:
            if not target.resolve().is_relative_to(folder):
                raise ValueError("Link leaves the project.")


def pack_result(root, stream):
    path = root / RESULT
    if path.is_symlink() or not path.is_dir():
        raise ValueError("Missing result directory.")
    remaining = MAX_RESULT
    with tarfile.open(mode="w:gz", fileobj=LimitedFile(stream, MAX_RESULT), compresslevel=1) as archive:
        for index, entry in enumerate(path.rglob("*")):
            mode = entry.lstat().st_mode
            if index >= 50000 or not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
                raise ValueError("Unsupported result file.")
            if stat.S_ISREG(mode):
                with os.fdopen(os.open(entry, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as src:
                    info = os.fstat(src.fileno())
                    remaining -= info.st_size
                    if not stat.S_ISREG(info.st_mode):
                        raise ValueError("Invalid result.")
                    if remaining < 0:
                        raise TooLarge("Oversized result.")
                    item = tarfile.TarInfo(str(entry.relative_to(root)))
                    item.size = info.st_size
                    archive.addfile(item, src)
    if remaining == MAX_RESULT:
        raise ValueError("Empty result.")


def validate(job):
    if not isinstance(job, dict) or set(job) != {"project", "scheme", "plan", "ios", "os"}:
        raise ValueError("Expected an Xcode project and scheme.")
    for value in job.values():
        if (not isinstance(value, str) or len(value) > 512 or value.startswith("-")
                or (value and not value.isprintable())):
            raise ValueError("Invalid test option.")
    path = Path(job["project"])
    if (path.is_absolute() or ".." in path.parts or path.suffix not in (".xcodeproj", ".xcworkspace")
            or not job["scheme"].strip()):
        raise ValueError("Use a relative Xcode project or workspace and a scheme.")
    if job["os"] and (not job["ios"] or not re.fullmatch(r"\d+(?:\.\d+){0,2}", job["os"])):
        raise ValueError("Use a numeric runtime version with --ios.")


def installed_environment(xcode=None):
    # Never forward the sending Mac's environment or credentials.
    env = {"PATH": f"{Path.home()}/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
           "HOME": str(Path.home()), "LANG": "en_US.UTF-8",
           "RUSTUP_HOME": str(Path.home() / ".rustup")}
    if xcode:
        env["DEVELOPER_DIR"] = str(xcode / "Contents/Developer")
    return env


def environment(paths):
    env = installed_environment(paths.xcode)
    for key, path in (("HOME", paths.home), ("TMPDIR", paths.temp), ("XDG_CACHE_HOME", paths.cache),
                      ("CLANG_MODULE_CACHE_PATH", paths.modules), ("SWIFT_MODULECACHE_PATH", paths.modules),
                      ("CARGO_HOME", paths.cache / "cargo"), ("TESTRELAY_ARCHIVES", paths.archives),
                      ("TESTRELAY_EXPORTS", paths.exports)):
        if path is None:
            continue
        path.mkdir(parents=True, exist_ok=True)
        env[key] = str(path)
    env["TMPDIR"] += "/"
    env["TMP"] = env["TEMP"] = env["TMPDIR"]
    env["TESTRELAY_ROOT"] = str(paths.root)
    return env


def validate_engine(job, engine):
    validate(job)
    if job["ios"] and engine not in (None, "tart"):
        raise ValueError("iOS tests require Tart VM. A Mac’s own desktop only runs macOS tests.")


def xcode_arguments(job, paths):
    validate_engine(job, "mac")
    project = job["project"]
    kind = "-project" if project.endswith(".xcodeproj") else "-workspace"
    args = ["/usr/bin/xcodebuild", "test", kind, project, "-scheme", job["scheme"],
            "-destination", "platform=macOS", "-parallel-testing-enabled", "NO", "-jobs", "2",
            "-derivedDataPath", str(paths.derived),
            "-clonedSourcePackagesDirPath", str(paths.checkouts),
            "-packageCachePath", str(paths.packages), "-disablePackageRepositoryCache",
            "-resultBundlePath", str(paths.root / RESULT)]
    if job["plan"]:
        args += ["-testPlan", job["plan"]]
    args.extend(f"{key}={path}" for key, path in paths.settings().items())
    args.extend(SIGNING)
    return args


def guest_image(ios):
    import vm_setup
    folder = vm_setup.default_image().with_name("iOS.nosync") if ios else vm_setup.selected_image()
    state = vm_setup.status(folder)
    if not state["supported"] or not state["tart"] or not state["templateBytes"]:
        raise ValueError(state["issue"] or f"Prepare Tart and {folder.name} before sharing.")
    return folder


def guest_command(job):
    import vm_run
    validate(job)
    destination = "platform=macOS"
    if job["ios"]:
        if "," in job["ios"]:
            raise ValueError("Use a single iOS device model.")
        destination = "platform=iOS Simulator,name=" + job["ios"]
        if job["os"]:
            destination += ",OS=" + job["os"]
    kind = "-project" if job["project"].endswith(".xcodeproj") else "-workspace"
    args = ["/usr/bin/xcodebuild", "test", kind, job["project"], "-scheme", job["scheme"],
            "-destination", destination, "-parallel-testing-enabled", "NO", "-jobs", "2",
            "-derivedDataPath", vm_run.ROOT + "/DerivedData",
            "-resultBundlePath", vm_run.ROOT + "/" + RESULT]
    if job["plan"]:
        args.extend(["-testPlan", job["plan"]])
    if not job["ios"]:
        args.extend(SIGNING)
    return args


def guest_worker(job):
    # A separate process owns TART_HOME, the mount and guest for one job.
    import threading
    import vm_cli
    import vm_run
    import vm_setup
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    threading.Thread(target=vm_cli.watch, args=(0,), daemon=True).start()
    command = guest_command(job)
    image = guest_image(job["ios"])
    vm_setup.configure_tart()
    root = Path.cwd().parent
    with vm_run.probe.vm_slot(True), (root / "snapshot.tar.gz").open("rb") as stream:
        with vm_run.desktop(image) as name:
            stop = threading.Event()
            if frame := os.environ.get("TESTRELAY_FRAME"):
                import runner_records
                threading.Thread(target=runner_records.mirror, args=(name, Path(frame), stop), daemon=True).start()
            try:
                return vm_run.run_guest(name, stream, command, "", 1800, result_dir=root / "returned")
            finally:
                stop.set()


def wait_for_vm(cancelled, record=None, limit=None):
    """Wait before the VM worker starts, so waiting is not counted as build time."""
    import vm_probe
    if vm_probe.vm_free():
        return
    print("Waiting for the VM. It is in use on this Mac.", file=sys.stderr, flush=True)
    if record:
        record.phase("Waiting")
    deadline = time.monotonic() + limit if limit else None
    while not vm_probe.vm_free():
        if cancelled():
            raise InterruptedError("Run cancelled.")
        if deadline and time.monotonic() >= deadline:
            raise ValueError("The VM on the host is in use. Stop it in Mac Build Tools there, or try again later.")
        time.sleep(0.5)


def run_child(args, root, env, cancelled, limit=1800, *, tart=False, watch=None):
    deadline = time.monotonic() + limit
    seen = 0

    def follow():
        # The child owns this file's offset. Read beside it.
        # One piece at a time, so endless output cannot hold off the checks below.
        nonlocal seen
        data = os.pread(log.fileno(), min(1 << 20, MAX_LOG - seen), seen) if watch and seen < MAX_LOG else b""
        seen += len(data)
        if watch:
            # Empty while Xcode is quiet, as it is for all a scheme's scripts do before the build.
            watch(data)
        return bool(data)

    with tempfile.TemporaryFile(dir=root) as log:
        child = sp.Popen(args, cwd=root / "project", env=env, stdin=sp.PIPE if tart else sp.DEVNULL,
                         stdout=log, stderr=sp.STDOUT, start_new_session=True)
        try:
            while child.poll() is None:
                if cancelled():
                    raise InterruptedError("Run cancelled.")
                if time.monotonic() >= deadline:
                    raise TimeoutError("Xcode exceeded the test deadline.")
                if os.fstat(log.fileno()).st_size > MAX_LOG:
                    raise ValueError("Xcode output exceeded 8 MiB.")
                follow()
                time.sleep(0.15)
        finally:
            if tart:
                # EOF also arrives if the host process disappears. Let the worker
                # stop Tart, delete the clone and detach the base before returning.
                child.stdin.close()
            else:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(child.pid, signal.SIGKILL)
            child.wait()
        while follow():
            pass
        log.seek(0)
        output = log.read(MAX_LOG + 1)
        if len(output) > MAX_LOG:
            raise ValueError("Xcode output exceeded 8 MiB.")
        return (child.returncode if child.returncode >= 0 else 128 - child.returncode), output


def check_summary(path, env):
    reply = sp.check_output(["/usr/bin/xcrun", "xcresulttool", "get", "test-results", "summary",
                             "--path", path], env=env, timeout=45, stderr=sp.PIPE)
    data = json.loads(reply)
    if data.get("result") != "Passed" or data.get("failedTests") != 0 or not data.get("passedTests"):
        raise ValueError("Xcode did not confirm any passing tests.")


def run_job(job, source, output, parent, cancelled, *, overrides=None, journal=None, tart=False, local=False,
            record=None):
    validate_engine(job, "tart" if tart else "mac")
    follow = {"watch": record.feed} if record else {}
    with locations.session(parent, overrides or {}, journal or parent / "pending-folders.json") as paths:
        root = paths.root
        project = root / "project"
        project.mkdir()
        unpack(source, project)
        path = (project / job["project"]).resolve()
        if not path.is_relative_to(project) or not path.is_dir():
            raise ValueError("Project missing from snapshot.")
        if cancelled():
            raise InterruptedError("Run cancelled.")
        if tart:
            guest_image(job["ios"])
            source.seek(0)
            with (root / "snapshot.tar.gz").open("xb") as archive:
                shutil.copyfileobj(source, archive)
            # With the test's own 30 minutes, this stays within the host's limit for one job.
            wait_for_vm(cancelled, record, None if local else 600)
            env = installed_environment()
            if record:
                env["TESTRELAY_FRAME"] = str(record.frame)
                record.phase("Starting VM")
            args = [sys.executable, "-IB", str(Path(__file__).with_name("network.py")),
                    "_guest", json.dumps(job)]
            code, log = run_child(args, root, env, cancelled, tart=True, **follow)
            root = root / "returned"
        else:
            env = environment(paths)
            if local:
                import disposable
                disposable.snapshot(disposable.sources(), paths.home)
            if cancelled():
                raise InterruptedError("Run cancelled.")
            if record:
                record.phase("Building")
            code, log = run_child(xcode_arguments(job, paths), root, env, cancelled, **follow)
        result = root / RESULT
        if result.exists():
            try:
                pack_result(root, output)
            except TooLarge:
                # The outcome and the log still count. Only the bundle stays behind.
                output.seek(0)
                output.truncate()
                log = log[:MAX_LOG-128] + b"\nThe Xcode result was over 128 MiB and was not kept. See the log above.\n"
        if code == 0:
            try:
                check_summary(result, env)
            except (ValueError, OSError, sp.SubprocessError):
                code, log = 1, log[:MAX_LOG-128] + b"\nNo passing tests confirmed in the Xcode result.\n"
        return code, log
