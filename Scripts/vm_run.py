"""Send an explicit test command and a snapshot of the candidate to a private Mac."""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess as sp
import tarfile
import tempfile

if __package__:
    from . import vm_probe as probe, vm_setup as setup
    from .prepare_image import regular
else:
    import vm_probe as probe
    import vm_setup as setup
    from prepare_image import regular


def git(root, *args):
    return sp.check_output(["/usr/bin/git", *args], cwd=root, timeout=60)


def pack_source(stream, root):
    """Transfer the same tracked and new files the validator fingerprints, never .git."""
    root = root.resolve()
    if git(root, "rev-parse", "--show-prefix").strip():
        raise ValueError("Run from the root of the Git worktree.")
    paths = git(root, "ls-files", "-z", "--cached", "--others", "--exclude-standard")
    with tarfile.open(fileobj=stream, mode="w:gz", compresslevel=1) as archive:
        for raw in dict.fromkeys(paths.split(b"\0")):
            if not raw:
                continue
            path = Path(os.fsdecode(raw))
            if path.is_absolute() or ".." in path.parts or ".git" in path.parts:
                raise ValueError("Invalid project path")
            source = root / path
            if source.parent.resolve() != source.parent:
                raise ValueError(f"Linked project directory: {path}")
            try:
                info = source.lstat()
            except FileNotFoundError:
                continue  # tracked deletion
            item = tarfile.TarInfo(str(path))
            item.mtime = int(info.st_mtime)
            item.mode = info.st_mode & 0o777
            if stat.S_ISLNK(info.st_mode):
                link = os.readlink(source)
                if os.path.isabs(link) or not (source.parent / link).resolve().is_relative_to(root):
                    raise ValueError(f"Link leaves the project: {path}")
                item.type, item.linkname = tarfile.SYMTYPE, link
                archive.addfile(item)
            elif stat.S_ISREG(info.st_mode):
                with regular(source) as file:
                    item.size = os.fstat(file.fileno()).st_size
                    archive.addfile(item, file)
            else:
                raise ValueError(f"Unsupported file or submodule: {path}")


def pack_products(stream, products):
    if (products.suffix != ".xctestproducts" or products.is_symlink() or
            not products.is_dir() or not (products / "Info.plist").is_file()):
        raise ValueError("Choose the .xctestproducts folder from xcodebuild build-for-testing.")
    sp.run(["/usr/bin/tar", "-czf", "-", "-C", products, "."], stdout=stream,
           env=dict(os.environ, COPYFILE_DISABLE="1"), check=True, timeout=180)


ROOT = "/private/tmp/testrelay-tests"
RESULT = "Tests.xcresult"
ARCHIVE = ROOT + ".tar.gz"

# Test code, all of its shell expansion and its writes are confined to the
# disposable guest. No host credentials, environment or directories are mounted.
EXECUTE = r'''
set -eu
test "$(/usr/sbin/sysctl -n kern.hv_vmm_present)" = 1
test "$(id -u)" != 0
umask 077
root=$1
version=$2
shift 2
mkdir "$root"
if [ -n "$version" ]; then
    if [ "$(/usr/bin/xcodebuild -version)" != "$version" ]; then
        echo "The guest and build Xcode versions differ." >&2
        exit 1
    fi
    folder="$root/Tests.xctestproducts"
else
    folder="$root/worktree"
fi
mkdir "$folder"
cd "$folder"
/usr/bin/tar -xzf "$root.tar.gz"
/bin/rm "$root.tar.gz"
export TESTRELAY_VM=1
export TESTRELAY_TEST_RESULTS="$root/Tests.xcresult"
export CASCADE_TEST_RESULTS="$TESTRELAY_TEST_RESULTS"
if [ -n "$version" ]; then
    cd "$root"
    set -- /usr/bin/xcodebuild test-without-building -testProductsPath "$folder" \
        -resultBundlePath "$CASCADE_TEST_RESULTS" -parallel-testing-enabled NO "$@"
fi
code=0
"$@" </dev/null 2>&1 || code=$?
printf '%s\n' "$code" > "$root/exit"
'''


def transfer(name, stream, archive=ARCHIVE):
    # A large regular file supplied directly to tart exec can be read as one
    # oversized RPC. Bound each request and verify the complete stream.
    digest = hashlib.sha256()
    stream.seek(0)
    for piece in iter(lambda: stream.read(3 << 20), b""):
        digest.update(piece)
        sp.run([probe.TART, "exec", "-i", name, "/bin/sh", "-c",
                'umask 077; cat >> "$1"', "mc-test", archive], input=piece, check=True, timeout=30)
    checksum = sp.check_output([probe.TART, "exec", name, "/usr/bin/shasum", "-a", "256", archive],
                               text=True, timeout=120)
    if checksum.split()[:1] != [digest.hexdigest()]:
        raise ValueError("The test files changed in transit. Discarding the VM.")


def confirm_tests(result):
    # Xcode may succeed when a filter selected zero tests. Count completed
    # tests from the exported bundle, independent of console output format.
    report = json.loads(sp.check_output(
        ["/usr/bin/xcrun", "xcresulttool", "get", "test-results", "summary", "--path", result],
        timeout=60))
    passed = report.get("passedTests") if isinstance(report, dict) else None
    if type(passed) is not int or passed < 1 or report.get("failedTests") != 0:
        raise ValueError("No passing test run in the Xcode result. Check the selected test identifiers.")
    print(f"Confirmed {passed} passing test{'s' if passed != 1 else ''} in the guest.", flush=True)


def run_guest(name, stream, command, version, timeout, *, result_dir=None):
    transfer(name, stream)
    sp.run([probe.TART, "exec", name, "/bin/sh", "-c", EXECUTE,
            "mc-test", ROOT, version, *command], timeout=timeout, check=True)
    # A guest failure is distinct from a test failure. Never retry on the host.
    summary = sp.check_output([probe.TART, "exec", name, "/bin/sh", "-c",
                               'cat "$1/exit"; if [ -d "$1/Tests.xcresult" ]; then echo result; fi',
                               "mc-test", ROOT], text=True, timeout=15).splitlines()
    if (len(summary) not in (1, 2) or not summary[0].isdigit() or
            not 0 <= int(summary[0]) <= 255 or summary[1:] not in ([], ["result"])):
        raise ValueError("Could not recover the guest test exit status.")
    if summary[1:]:
        if result_dir is None:
            results = Path.home() / "Library/Logs/TestRelay/Tests"
            results.mkdir(mode=0o700, parents=True, exist_ok=True)
            out = Path(tempfile.mkdtemp(dir=results, prefix="run-"))
        else:
            out = result_dir
            out.mkdir(mode=0o700)
        try:
            probe.receive_result(name, out, result=RESULT, source=ROOT)
        except BaseException:
            shutil.rmtree(out)
            raise
        if version and summary[0] == "0":
            confirm_tests(out / RESULT)
    elif version and summary[0] == "0":
        raise ValueError("Xcode returned no test result bundle.")
    return int(summary[0])


@contextlib.contextmanager
def desktop(folder, *, window=False, memory_gib=None):
    # Leave room for the iOS runtime only when one is installed. A 1x
    # display avoids clipping normal Mac windows without a Retina buffer.
    memory = memory_gib if memory_gib is not None else (8 if setup.image.runtime_info(folder) else 4)
    with probe.local_image(folder) as base, probe.guest(
            base, window=window, cpus=4, display="1440x900px@80", memory_gib=memory) as name:
        yield name


def run(folder, command, *, products=None, window=False, timeout=600, memory_gib=None):
    setup.configure_tart()
    setup.inspect_image(folder)
    with probe.vm_slot(True), tempfile.TemporaryFile() as stream:
        if products is not None:
            version = sp.check_output(["/usr/bin/xcodebuild", "-version"], text=True, timeout=30).strip()
            pack_products(stream, products)
        else:
            if not command:
                raise ValueError("Supply a command after --.")
            version = ""
            pack_source(stream, Path.cwd())
        with desktop(folder, window=window, memory_gib=memory_gib) as name:
            return run_guest(name, stream, command, version, timeout)
