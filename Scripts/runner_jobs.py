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
import subprocess as sp
import tarfile
import tempfile
import time

import runner_locations as locations

MAX_PROJECT = 512 << 20
MAX_RESULT = 128 << 20
MAX_LOG = 8 << 20
RESULT = "Tests.xcresult"


class LimitedFile:
    def __init__(self, file, cap):
        self.file, self.cap = file, cap

    def write(self, data):
        if self.file.tell() + len(data) > self.cap:
            raise ValueError("Transfer too large.")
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
                    if not stat.S_ISREG(info.st_mode) or remaining < 0:
                        raise ValueError("Invalid or oversized result.")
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
        path.mkdir(parents=True, exist_ok=True)
        env[key] = str(path)
    env["TMPDIR"] += "/"
    env["TMP"] = env["TEMP"] = env["TMPDIR"]
    env["TESTRELAY_ROOT"] = str(paths.root)
    return env


def xcode_arguments(job, paths, device):
    validate(job)
    if bool(job["ios"]) != bool(device):
        raise ValueError("Missing or unexpected device.")
    project = job["project"]
    kind = "-project" if project.endswith(".xcodeproj") else "-workspace"
    destination = "platform=iOS Simulator,id=" + device if device else "platform=macOS"
    args = ["/usr/bin/xcodebuild", "test", kind, project, "-scheme", job["scheme"],
            "-destination", destination, "-parallel-testing-enabled", "NO", "-jobs", "2",
            "-derivedDataPath", str(paths.derived),
            "-clonedSourcePackagesDirPath", str(paths.checkouts),
            "-packageCachePath", str(paths.packages), "-disablePackageRepositoryCache",
            "-resultBundlePath", str(paths.root / RESULT)]
    if job["plan"]:
        args += ["-testPlan", job["plan"]]
    args.extend(f"{key}={path}" for key, path in paths.settings().items())
    return args


def run_child(args, root, env, cancelled, limit=1800):
    deadline = time.monotonic() + limit
    with tempfile.TemporaryFile(dir=root) as log:
        child = sp.Popen(args, cwd=root / "project", env=env, stdin=sp.DEVNULL,
                         stdout=log, stderr=sp.STDOUT, start_new_session=True)
        try:
            while child.poll() is None:
                if cancelled():
                    raise InterruptedError("Run cancelled.")
                if time.monotonic() >= deadline:
                    raise TimeoutError("Xcode exceeded the test deadline.")
                if os.fstat(log.fileno()).st_size > MAX_LOG:
                    raise ValueError("Xcode output exceeded 8 MiB.")
                time.sleep(0.15)
        finally:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGKILL)
            child.wait()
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


def run_job(job, source, output, parent, cancelled, devices, *, overrides=None, journal=None):
    validate(job)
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
        env = environment(paths)
        with devices.destination(job) as device:
            if cancelled():
                raise InterruptedError("Run cancelled.")
            code, log = run_child(xcode_arguments(job, paths, device), root, env, cancelled)
        result = root / RESULT
        if result.exists():
            pack_result(root, output)
        if code == 0:
            try:
                check_summary(result, env)
            except (ValueError, OSError, sp.SubprocessError):
                code, log = 1, log[:MAX_LOG-128] + b"\nNo passing tests confirmed in the Xcode result.\n"
        return code, log
