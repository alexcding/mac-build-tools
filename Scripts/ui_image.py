"""Prepare the UI-test variant of the pinned image inside disposable macOS guests."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import time

if __package__:
    from . import prepare_image as image, vm_probe as probe
else:
    import prepare_image as image
    import vm_probe as probe


# This program is data on the host. Only Tart's private guest receives it.
# The pinned source has no personal files. Refuse different layouts, provisioned
# runners, shared volumes and any guest with active CI services.
GUEST_PROFILE = r'''
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess as sp
import sys
import time


def check(ok, message):
    if not ok:
        sys.exit(message)


def read(*args):
    return sp.check_output(args, text=True).strip()


def root(*args):
    sp.run(['/usr/bin/sudo', '-n', *args], check=True)


home = Path('/Users/admin')
brew = Path('/opt/homebrew')
agent = brew / 'bin/tart-guest-agent'
xcode = Path('/Applications/Xcode_27.3.app')
runner = Path('/Users/runner')
check(sys.argv[1:] in (['prepare'], ['verify'])
      and read('/usr/sbin/sysctl', '-n', 'kern.hv_vmm_present') == '1'
      and Path.home() == home == home.resolve() and read('/usr/bin/id', '-un') == 'admin'
      and not Path('/Volumes/My Shared Files').exists() and 'virtiofs' not in read('/sbin/mount')
      and read('/usr/bin/xcodebuild', '-version') == 'Xcode 27.3\nBuild version 27C47'
      and read('/usr/bin/xcode-select', '-p') == str(xcode / 'Contents/Developer'),
      'Expected an isolated Xcode 27.3 guest')
check(brew.resolve() == brew and agent.resolve() == brew / 'Cellar/tart-guest-agent/0.16.0/bin/tart-guest-agent'
      and os.access(agent, os.X_OK), 'Unexpected guest agent')
for line in read('/usr/bin/otool', '-L', agent).splitlines():
    if line.startswith(('\t', ' ')):
        check(line.strip().startswith(('/usr/lib/', '/System/Library/')), 'Extra guest agent dependency')

services = ('actions-runner', 'actions.runner', 'runner.listener', 'runner.worker', 'gitlab-runner', 'buildkite-agent')
for folder in (Path('/Library/LaunchDaemons'), Path('/Library/LaunchAgents'), home / 'Library/LaunchAgents'):
    for path in folder.glob('*.plist'):
        service = str(plistlib.loads(path.read_bytes())).lower()
        check(not any(name in service for name in services), 'Unexpected CI service in guest')
for cmd in (['/bin/ps', '-axo', 'comm='], ['/bin/launchctl', 'list']):
    active = read(*cmd).lower()
    check(not any(name in active for name in services), 'Unexpected active CI runner')

tools = ['actions-runner', 'android-sdk', '.android', 'flutter', '.pub-cache', '.config/flutter',
         '.dart-tool', '.rbenv', '.cache/gem', '.homebrew', '.npm', 'Library/Caches/Homebrew', 'Library/pnpm']
clt = Path('/Library/Developer/CommandLineTools')
gcm = Path('/usr/local/share/gcm-core')
helper = Path('/usr/local/bin/git-credential-manager')
paths = Path('/private/etc/paths.d/homebrew')
profile = home / '.zprofile'
git = home / '.gitconfig'
# This optional visionOS package belongs to this exact publisher build.
# Leave every other platform and all OS volumes alone.
identifier = 'A31C0D06-D17C-40B1-B855-D113C16D0FE7'
library = Path('/Library/Developer/CoreSimulator')
asset = library / 'Cryptex/Images' / identifier
if sys.argv[1] == 'prepare':
    check(runner.is_symlink() and os.readlink(runner) == str(home)
          and (home / 'actions-runner/run.sh').is_file()
          and not any((home / 'actions-runner' / f).exists() for f in ('.runner', '.credentials'))
          and (home / 'android-sdk/cmdline-tools').is_dir() and (home / 'flutter/bin/flutter').is_file()
          and profile.resolve() == profile == (home / '.profile').resolve() and git.resolve() == git
          and helper.is_symlink() and helper.resolve() == gcm / 'git-credential-manager'
          and paths.read_text().strip() == '/opt/homebrew/bin', 'Unexpected template layout')
    package = asset / 'Restore/141-78416-077.dmg'
    info = str(plistlib.loads((library / 'Images/images.plist').read_bytes()))
    check(asset.resolve() == asset and package.resolve() == package and package.is_file()
          and package.stat().st_size == 7708023284 and identifier in info
          and 'com.apple.CoreSimulator.SimRuntime.xrOS-27-3' in info and '24N310' in info
          and not any(p.stat().st_flags & getattr(stat, 'SF_RESTRICTED', 0) for p in (asset, package)),
          'Unexpected visionOS package')
    root('/bin/rm', '-r', asset)
    video = home / 'Library/Application Support/com.apple.wallpaper/aerials/videos/4207734D-74FE-4F92-B5E1-6EC8DEE24A15.mov'
    if video.is_file() and video.resolve() == video and video.stat().st_size == 605456066:
        video.unlink()
    for domain, key, value in [('WindowManager', 'StandardHideWidgets', 'true'),
                               ('WindowManager', 'StageManagerHideWidgets', 'true'),
                               ('loginwindow', 'TALLogoutSavesState', 'false'),
                               ('loginwindow', 'LoginwindowLaunchesRelaunchApps', 'false')]:
        sp.run(['/usr/bin/defaults', 'write', 'com.apple.' + domain, key, '-bool', value], check=True)
    for name in ['com.apple.helpd', 'com.apple.GeoServices', 'com.apple.VisualIntelligenceCore',
                 'com.apple.visualintelligenced', 'com.apple.parsecd', 'GeoServices']:
        cache = home / 'Library/Caches' / name
        if cache.is_dir() and cache.resolve() == cache:
            shutil.rmtree(cache, ignore_errors=True)
    for name in tools:
        path = home / name
        check(path.resolve() == path, 'Unexpected tool link')
        if path.is_dir():
            shutil.rmtree(path)
    # The runner alias points to the entire home. Unlink the alias only.
    root('/bin/unlink', runner)
    root('/bin/unlink', helper)
    root('/bin/unlink', paths)
    profile.write_text('export LANG=en_US.UTF-8\n')
    config = ['/usr/bin/git', 'config', '--file', str(git)]
    for key in set(read(*config, '--name-only', '--list').splitlines()):
        if key == 'credential.helper' or key.startswith('filter.lfs.'):
            sp.run([*config, '--unset-all', key], check=True)
    for directory in (gcm, clt):
        check(directory.resolve() == directory and directory.is_dir(), 'Unexpected package directory')
        root('/bin/rm', '-rf', directory)
    root('/usr/sbin/pkgutil', '--forget', 'com.microsoft.gitcredentialmanager')

    # Keep the signed agent at its launchd path, including its symlink target.
    for directory, keep in [(brew, {'Cellar', 'bin', 'opt'}), (brew / 'Cellar', {'tart-guest-agent'}),
                            (brew / 'bin', {'tart-guest-agent'}), (brew / 'opt', {'tart-guest-agent'})]:
        check(directory.resolve() == directory and directory.is_dir(), 'Unexpected package link')
        remove = [p for p in directory.iterdir() if p.name not in keep]
        if remove:
            root('/bin/rm', '-rf', *remove)
    sp.run(['/bin/sync'], check=True)
    time.sleep(12)  # Let the guest issue disk discard requests before shutdown.

for path in [runner, helper, paths, clt, gcm, asset, brew / 'bin/brew', *(home / name for name in tools)]:
    check(not os.path.lexists(path), 'Package still present: ' + str(path))
check({p.name for p in (brew / 'Cellar').iterdir()} == {'tart-guest-agent'}, 'Unexpected Homebrew package')
sp.run(['/usr/bin/xcodebuild', '-checkFirstLaunchStatus'], check=True)
sp.run(['/bin/zsh', '-lc', 'set -e; git --version; /usr/bin/xcrun --find clang; /usr/bin/xcrun --find xctest'],
       check=True)
'''


def profile(name, action):
    if action not in ("prepare", "verify") or not re.fullmatch(r"mc-probe-[0-9a-f]{32}", name):
        raise ValueError("Expected a disposable Mac Build Tools guest")
    subprocess.run([probe.TART, "exec", "-i", name, "/usr/bin/python3", "-I", "-", action],
                   input=GUEST_PROFILE.encode(), check=True, timeout=480)


def stop_guest(name):
    started = time.monotonic()
    subprocess.run([probe.TART, "stop", name, "--timeout", "55"], timeout=65, check=True)
    if time.monotonic() - started >= 55:
        raise RuntimeError("Shutdown timed out. Discarding the incomplete image.")
    probe.require_local_base(name)
    return Path(os.environ["TART_HOME"]) / "vms" / name


def save_stopped_copy(name, source, destination):
    vm = stop_guest(name)
    destination.mkdir(mode=0o700)
    for file in ("manifest.json", "config.json", "disk.img", "nvram.bin"):
        folder = source if file in ("manifest.json", "config.json") else vm
        with image.regular(folder / file) as stream:
            image.clone_file(stream, destination / file, 0o400)


def checksum(folder, name):
    digest = hashlib.sha256()
    with image.disk_stream(folder, name) as stream:
        for block in iter(lambda: stream.read(4 << 20), b""):
            digest.update(block)
        if stream.tell() == 0:
            raise ValueError(f"Empty {name}")
    return "sha256:" + digest.hexdigest()


def write_receipt(folder, payload=None, *, encoding="ULFO"):
    disk = image.disk_name(folder)
    if (disk == "disk.dmg") != (payload is not None):
        raise ValueError("Expected the payload checksum for compressed storage only")
    files = {name: checksum(folder, name) for name in ("manifest.json", "config.json", "nvram.bin", disk)}
    if (files["manifest.json"] != "sha256:" + image.DIGEST or
            files["config.json"] != image.source_layers(folder)[0]["digest"]):
        raise ValueError("The source metadata changed during preparation")
    receipt = {"source": image.IMAGE, "files": files, "changes": [
        "Removed GitHub Actions runner and alias, GitLab Runner and Buildkite agent",
        "Removed Android, Flutter, other Homebrew tools, package caches and Git Credential Manager",
        "Kept the Tart Guest Agent and full Xcode. Removed duplicate standalone Command Line Tools.",
        "Removed the preloaded visionOS package, aerial video and optional caches. Disabled widgets and app restoration."
    ]}
    if payload:
        receipt["changes"].append(f"Compressed guest disk with Disk Utility {encoding}.")
        receipt["payload"] = {"disk.img": payload}
    save_receipt(folder, receipt)


def save_receipt(folder, receipt):
    with (folder / "local-checksums.json").open("x") as output:
        json.dump(receipt, output, indent=2)
        output.write("\n")
        os.fchmod(output.fileno(), 0o400)


def prepare(source, *, compact=None, release_source=None):
    """Called by install() only after publisher verification, inside its private staging directory."""
    result = source.parent / "ui-only"
    payload = None
    encoding = image.COMPRESSION_FORMATS.get(compact)
    with probe.vm_slot(True):
        print("Preparing the UI-test image in a private offline guest", flush=True)
        with probe.local_image(source) as base, probe.guest(base) as name:
            profile(name, "prepare")
            save_stopped_copy(name, source, result)
        if release_source:
            release_source()
        if compact:
            if __package__:
                from .compact_image import compress
            else:
                from compact_image import compress
            result, payload = compress(result, encoding=encoding)
        # Boot another clone. Never include test products or results in the published disk.
        with probe.local_image(result) as base, probe.guest(base) as name:
            profile(name, "verify")
            probe.run_test(name, source.parent, False, build_in_guest=True)
    write_receipt(result, payload, encoding=encoding)
    return result
