# Mac Build Tools

Run trusted commands on your Mac in disposable APFS copies. Keep your login,
developer tools, Xcode installation and global apps. The dashboard, menu bar,
CLI and stdio MCP server run locally. Ordinary workspaces need no VM or
additional account. For a separate desktop, use
[Isolated Mac](#isolated-mac-for-macos-tests-and-ios-simulator) with a
prepared macOS VM.

**A disposable workspace shares the macOS session.** It cannot give arbitrary
installed apps, XCUITest or Simulator their own system pointer or keyboard focus.
The default desktop runs inside one window. Its tools use native controls,
and a cooperating AppKit process can publish its view there. The optional
extended display supports targeted background actions in separate apps.
For real XCUITest on a separate desktop, use
[`mbt vm run`](#run-a-test-command-in-a-disposable-mac). This
optional mode works from the CLI.

## Build Cache

Select **This Mac**, then **Build Cache**, for Swift package snapshots, compiler
settings and storage usage. See [Build Cache](README.md#build-cache) for direct
Xcode setup and CI commands. Its **Projects** and **Tart VM** tabs have the environments below.

## Disposable Locations

Choose **Test Folders** on **This Mac** to see the folders a local test run uses. **Created
fresh** means each run starts with an empty location, including Derived Data,
package caches and build products. **Test run** stands for the private folder
created for that run. Xcode and returned test results are kept.

Search by name or path. **Edit** picks a new parent or replaces a cloned file. The minus button
removes the entry from the list. Changes save immediately. **Undo** reverses
the most recent change. **Restore** brings back individual defaults or resets
all built-in paths without changing the list of added files.

Removing Archives or Exports disables its folder and build variable.
Required test folders return to private defaults even when removed from the
list. Xcode and results use their normal defaults. The CLI accepts the same
choices, for example `mbt locations --archives removed` and
`mbt locations --archives default`.

Use **Add Location** or drop files and folders from your home directory to
start each test with a writable APFS clone. For example, selecting
`~/.config/demo` gives each run its own `$HOME/.config/demo`. Changes to
that copy are discarded. Removing a location from the list leaves the
original untouched. Absolute paths to the original still reach it.

**Test Isolation** or `mbt locations --check` verifies that the runner
can write to all temporary build locations, clone the selected items and
clean up. It does not launch Xcode or a simulator.

Additional locations apply only to local `mbt test` runs using the
Mac engine. Remote jobs and Tart VMs never receive these extra files.
Choose files that test code may read. Links, special files, overlapping
entries and Mac Build Tools's private network settings are rejected.

## Network test runner

Use a spare Mac as a [native Xcode test runner](NETWORK-RUNNER.md).
Pair a Mac under **Settings → Macs that can use this one**. Use
`mbt hosts`, `mbt pair mini` and `mbt test --host mini`
on the sender. macOS and iOS tests run on the other Mac itself, or in a
disposable Tart VM with a prepared template.

## Try it

Use macOS 14 or later, Swift 6 and an APFS volume. From this checkout run

```sh
swift build -c release
tool="$(swift build -c release --show-bin-path)/MacBuildTools"
"$tool" doctor
"$tool" run -- sh -ec 'whoami; echo scratch > README.md; cat README.md'
head -1 README.md
"$tool" demo
```

The original README still starts with `# Mac Build Tools`. The demo runs three
text and button checks. To watch, select the running job from the menu bar. No Screen Recording or
Accessibility approval is needed for the demo.

`Scripts/package.sh` uses Xcode to bundle DesktopProbe.app inside an ad hoc
signed Mac Build Tools.app and prints its location. The executable in `Contents/MacOS` doubles as the CLI. Use
`mbt app --menu-bar` to start just the menu. Closing the dashboard
keeps active work running. **Stop** asks the command to end and removes the
workspace when it exits.

## Menu bar and windows

Click a running session in the menu bar list to bring its window forward.
A minimized desktop returns to the same session. Commands and offscreen jobs
open a resizable window with their files or latest published frame. Use the
expand button, the green window control or Control-Command-F to toggle full
screen. Closing a command preview leaves the command running. Closing the
virtual desktop ends its disposable session.

The list and window show two readings for local sessions. Hover over a reading
for details.

- **Memory** combines the physical footprints of Mac Build Tools and the direct
  child process every two seconds. Other helpers and system services are excluded.
- **Storage** counts regular file data private to the temporary workspace on
  APFS every five seconds. Shared clone blocks are excluded. The tooltip also
  shows the logical size, which includes shared data. Links to installed tools
  are never followed. A dash means the reading is unavailable.

## What each command gets

| Disposable copy | Shared with the logged-in Mac |
| --- | --- |
| Project, temporary HOME, TMPDIR and redirected package caches | User identity, process environment, read access and system services |
| Executables in ~/bin, ~/.local/bin, ~/.cargo/bin and ~/.bun/bin | External symlink targets, other PATH entries, Homebrew and selected Xcode |
| Rustup settings, local aliases and user .app bundles in ~/Applications | Installed Rust toolchains, /Applications and /System/Applications |
| One optional preview PNG per workspace | Native desktop, focus, pointer and keyboard |

Select a project folder in **Command**, or run the CLI from that folder.
The app inherits its launch environment. A Finder launch can have a different
PATH from Terminal. Common Homebrew and user tool paths are added. Mac Build Tools
does not run your login scripts. The child receives `MBT_ROOT` and
`MBT_APPLICATIONS`, a colon-separated list of app directories.
macOS Launch Services can still select an already running app.

Only the selected developer files are copied by default. Include additional
files or directories with **Also copy** (comma-separated paths relative to
your home) or repeat `--copy-home`. Choose paths that do not overlap the
existing copies. For example, if you have a personal .editorconfig, run

```sh
mbt run --copy-home .editorconfig -- sh -c 'cat "$HOME/.editorconfig"'
```

Use trusted code only. The project and extra paths may contain credentials,
and commands inherit environment variables. The deprecated macOS
`sandbox-exec` filter limits direct file writes to the workspace and terminal
devices. It does not prevent reads, network traffic, Keychain access, changes
through other services or an app opening on your real desktop. Keychain data,
system preferences, simulator state and running processes are outside the
copy. Deleting the workspace cannot undo changes to those resources.

The CLI returns the child's exit status. Normal exit, command failure and
handled termination remove the session folder. A crash, forced kill or
detached service can leave files behind. Session directories have names
like `macbuildtools-<UUID>` under the system temporary directory. Menu records
under `~/Library/Caches/com.alexcding.macbuildtools/Active` contain job metadata.
The menu shows a published frame or up to four workspace filenames.

Keep the source and temporary folder on the same APFS volume. The project
copy skips .git, .build and DerivedData at every depth. It rejects absolute
links, parent-relative links and special files. Avoid editing the source
during preparation. A trusted build that cannot run under the filter may use
`mbt run --workspace-only -- swift build`. This skips the developer
profile and allows writes outside the project copy.

## Offscreen tests for your own AppKit views

Add this Swift package's **MacBuildToolsKit** library to a macOS test executable.
Create an unattached view with a nonzero frame on the main actor. Give buttons
an explicit target and action. For a field at (73, 118) and button at (342, 118)
measured from the top left in points, the test can use

```swift
import AppKit
import MacBuildToolsKit

@MainActor
func exercise(_ panel: NSView) throws {
    let test = try OffscreenView(panel)
    try test.click(x: 73, y: 118)
    try test.type("Hello")
    try test.publish()
    try test.click(x: 342, y: 118)
    try test.publish()
}
```

Build the test executable first, then use `mbt run -- /absolute/path/to/test`.
Assert your own application state after each action. See
[the runnable example](Sources/MacBuildTools/OffscreenDemo.swift). The helper
hit-tests the view, edits an enabled plain text field and invokes buttons
through AppKit. It never posts system mouse or keyboard events. It does not
simulate hardware, input methods, arbitrary custom controls, menus or OS dialogs.
Your own event handlers can still perform external actions.

`snapshot()` returns a PNG. `publish()` replaces the workspace's last frame
when `MBT_FRAME` is set. Dashboard and menu previews read this file
(up to 8 MiB). The frame disappears with the workspace.

## Watch an AppKit unit test

Run `mbt display`, then choose **Automation → Run unit test**.
To launch straight into the test, run the executable in the packaged app.

```sh
"/Users/Shared/Mac Build Tools.app/Contents/MacOS/mbt" display --unit-test
```

The viewer opens without asking to become the active app. A separate XCTest
process creates DesktopProbe’s AppKit form without a window, types into its
text field, presses Confirm and checks the resulting label. The orange dot
marks the local click position. **Test log** opens XCTest output. **Run again**
repeats the test. Closing the viewer removes the workspace. A full Xcode
installation must be selected. The command keeps the viewer open for inspection.

For your own AppKit unit tests, use the [sample XCTest](Examples/Probe/UnitTests/ProbeFormTests.swift)
as a guide. Import MacBuildToolsKit in your test target, call `publish()` after
each visible change, and run the trusted, compiled test bundle from the
desktop’s Shell. A headless test must keep its views detached. Mac Build Tools
cannot redirect windows or system input from arbitrary tests. For tests that
launch apps with `XCUIApplication`, use the VM option below.

## Desktop inside a window

Run `mbt display` to open the legacy workspace viewer. The
default viewer draws its own Dock, desktop icons and windows. No extra display,
Screen Recording, Accessibility grant or separate login is needed. There is
no screen stream in this mode. Input goes to ordinary local controls.

Use the Dock to bring a tool forward or restore it. Drag a title bar to move
a window, double-click to zoom, or drag its lower-right corner to resize it.
The desktop limits windows to the area above the Dock.

Choose **Resolution** from the menu bar icon or **View → Resolution**,
or use the size menu at the bottom of the viewer. **Fit Window** follows the
available space. Fixed sizes from 1024 × 768 to 2560 × 1440 scale the desktop
to fit with its aspect ratio intact. Changing this size affects only the
viewer’s layout. The full-screen control beside the size picker and
Control-Command-F toggle the entire viewer. Green controls inside the
desktop zoom an individual tool.

- **Files** browses the copy. Right-click to rename items, move them to the
  session Trash or recover them into Project. Files created under
  `$HOME/Desktop` also appear on the desktop.
- **Shell** runs commands in the folder shown in Files.
- **Browser** opens HTTP and HTTPS test pages in a WebKit view with a
  nonpersistent website data store. Close its window to end the browser session.
- **Test App** starts the packaged DesktopProbe.app in a separate process.
  Its AppKit form stays detached from the system desktop. A pipe carries
  input and the app publishes its rendered form. Click **Run check** to
  watch the probe enter and confirm three phrases. This tool needs the
  packaged build. Closing the pane ends the process.
- **Isolated Mac** opens a separate guest window. Only the guest can provide
  its Simulator, apps and desktop. See below.
- **Automation** shows the latest image from a test launched through Shell.
  Call `OffscreenView.publish()` or atomically replace `$MBT_FRAME`
  with a PNG up to 8 MiB. The first frame opens the pane. Click **Run demo**
  in an empty Automation window to see the built-in test.

**Scope.** The tools are part of Mac Build Tools. They do not control your
Finder or system Dock. macOS can still access the workspace under your
login. The viewer does not intercept arbitrary app windows or Device Hub. Running a GUI program or XCUITest in Shell can still put windows
or input on your regular desktop. Use trusted scripts only.

Closing the desktop or choosing **Stop & delete** stops the managed processes
and deletes the temporary workspace. Shared services and simulator state
are outside that workspace.

## Isolated Mac for macOS tests and iOS Simulator

Choose **Isolated Mac** in the viewer Dock. The signed app
from `Scripts/package.sh` uses Apple's Virtualization framework. It runs a private
APFS copy of a local macOS image. It does not need Docker, a running Tart
service or an additional account on your Mac.

### Get an image

You can use your own trusted, shut-down [Tart VM](https://github.com/openai/tart).
Install Xcode, an iOS runtime and your projects inside it first. Put the VM
folder in your VM folder (`mbt vm folder` shows it) or select it in place.

Alternatively, on Apple silicon with macOS 27 or later, the optional script
below fetches the [Cirrus Labs Xcode 27.3 image](https://github.com/cirruslabs/macos-image-templates/pkgs/container/macos-golden-gate-xcode).
Use [Tart](https://github.com/openai/tart/blob/main/docs/quick-start.md) on
your PATH for the download. This third-party CI image includes development
tools and uses a publicly documented guest login. Keep personal credentials
and production secrets out of this guest.

**The download is 70.27 GB.** Allow about 87.24 GB for the unpacked base plus
room for session writes. The downloader uses a private temporary Tart home
on the same volume. It checks the pinned manifest, config, NVRAM and all
uncompressed disk layers before publishing the read-only base in the folder you name.
It will never overwrite an existing folder.

For a **new compressed UI-test base**, run

```sh
Scripts/prepare_image.py --folder "$(mbt vm folder)" --download --ui-only --compact
Scripts/prepare_image.py --folder "$(mbt vm folder)" --verify-local
```

`--ui-only` still needs the full download and temporary disk space on first
install. It can also be used with `--from-cache` and a previously downloaded
original. It never modifies an existing library image. After verification,
it starts a disposable offline guest, removes the GitHub Actions runner,
GitLab Runner, Buildkite agent, Android, Flutter, Homebrew packages, caches,
duplicate standalone Command Line Tools, the preinstalled visionOS runtime
and a large aerial video. It hides desktop widgets and disables app restoration.
Full Xcode, the Tart Guest Agent, Apple system apps and the signed system
volume stay intact. A second private boot checks the cleanup and builds
and runs DesktopProbe's macOS UI test from the finished disk before the
base appears in the library. The host needs Tart and Xcode's `xcresulttool`.
This image has the iOS Simulator SDK. Running an iOS device requires an
additional runtime.

### Disk space and startup time

These are measurements from one Apple silicon Mac with the Xcode 27.3 base,
two virtual CPUs and 4 GiB of guest RAM. Sizes are allocated decimal GB for
the whole base folder. The test column includes the guest build and result
transfer after login and preflight. Timings vary with the host and cache.

| Options on a new import | Base | Desktop login | Build and UI test |
| --- | ---: | ---: | ---: |
| `--ui-only` | 42.8 GB | — | — |
| `--ui-only --compact` | 33.2 GB | 41 s | 37 s |
| `--ui-only --compact small` | 31.3 GB | ~180 s | 153 s |

Compression requires macOS 27 or later and a viewer built with the macOS
27 SDK. Allow about 135 GB free for a fresh download with compression.
The installer releases its private download and source clone after the
clean guest shuts down. It then stages the sparse disk on an APFS volume,
compresses it with Disk Utility and checks the SHA-256 of the entire disk
inside the archive. A cache supplied with `--from-cache` stays in place.

The viewer mounts a private clone of `disk.dmg` read-only in a hidden
session folder. [DiskImageKit](https://developer.apple.com/documentation/diskimagekit)
combines the base with a writable sparse overlay. Booting does not require
unpacking another full disk. The command-line probe uses a private Disk
Utility shadow file for Tart. Each session gets its own NVRAM and writes.
Closing the session ejects its volume and discards the writes. A compressed
folder can be used with Mac Build Tools or `vm_probe.py --image`. For a
standalone Tart disk, omit `--compact`.

For the full, unmodified image, add `--folder FOLDER` to `Scripts/prepare_image.py --download`
and check it offline with `Scripts/prepare_image.py --verify --folder FOLDER`.

For an image customized after installation, `--verify-local` checks
`local-checksums.json` when present. The receipt records the original image
reference and SHA-256 values for the manifest, configuration, disk and NVRAM.
This detects accidental changes since customization. Only `--verify` checks
the entire disk against the publisher's manifest. Imports always require
the publisher's original image.

### Start a session

The library shows complete images and their base disk allocation. Choose
**Start Private Copy**. **Choose VM Folder…** lets you use a local folder
containing `config.json`, `nvram.bin` and either `disk.img` or `disk.dmg`
outside the library.
The folder needs to be on the same APFS volume as the system temporary
folder. Shut the base down first. Mac Build Tools can reopen its own frozen
simulator layer. Foreign Tart stacks and suspended bases are unsupported.

```sh
mbt display --isolated
mbt display --isolated --base "$(mbt vm folder)/readonly.nosync"
```

The second command boots directly from a private copy. The `--simulator`
alias opens the same guest viewer. Neither command downloads an image or
starts a host simulator. Open Xcode and Simulator inside the guest desktop.
A compatible guest and runtime are required. Starting the Mac alone does
not start or verify an iOS device.

Ordinary Simulator UI tests can run without an Apple Account in Xcode.
[Physical devices and some app capabilities](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)
can require a team or provisioning profile. Keep your signing keys off a
shared test image. The iOS Simulator SDK lets Xcode compile a test, but
running it also requires a matching iOS runtime. Check **Xcode → Settings →
Components → Other Installed Platforms** in the guest. Prepare the
[runtime](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)
in a dedicated [simulator template](#simulator-templates) before starting
disposable, offline copies. A runtime installed on the host is unavailable
to the guest.

The [native VM view](https://developer.apple.com/documentation/virtualization/vzvirtualmachineview)
shows the guest display and sends input to it. The guest gets no network
adapter, host folders, shared clipboard or host control socket. The viewer
starts with two virtual CPUs and 4 GiB of RAM, or the guest's declared minimum
if higher. A simulator template uses four CPUs and 8 GiB. The status bar measures the host memory footprint of the viewer
and the Apple VM process holding this session's private disk. This includes
virtualization overhead and can exceed the memory assigned to the guest.
If the process cannot be identified, the label switches to **assigned**.
Private storage excludes shared APFS blocks.

Choose **Suspend** to save the desktop on disk and release the VM's memory.
The session stays in the menu with a **Suspended** label. **Resume** restores
the same session, including open apps. Tests and commands cannot make progress
while suspended. The saved state lives inside the disposable session and
requires the same host. Keep the window open until you are done with it.

For the lowest active memory use, start a fresh private copy for each test
and stop it when the test finishes. On one Apple silicon host with macOS
27.3.1 and the Xcode 27.3 image, the host reported about 4.3 GiB for a fresh
desktop and viewer, 43 MiB for the suspended viewer, and 7.8 GiB after
restoring the desktop. These are process footprints, including compressed
memory. The 4 GiB guest setting is not a cap on the host footprint.

Use **Stop & delete** or close the window to discard the copy. A crash or a
forced kill can leave a temporary folder. Keep the base free of personal
credentials. Anything saved in it is visible to each new guest.

The ordinary Shell, `run` and `--extended` modes still use your login.
Use the guest desktop for tools that must stay away from your local devices.

## Background Mac app trial

Run `mbt display --background` from the packaged app to open
**Mac Build Tools • App Preview**. A separate DesktopProbe.app process renders
its AppKit form offscreen. Select **Run Check** in the toolbar to enter and
confirm three phrases. Drag an edge to resize the panel. Closing it deletes
the workspace. Use the box in the menu bar to choose **Show Preview** or
**Quit**. This mode uses no extra display, VM, Simulator or screen capture.

### Optional monitor for native window tests

**Adding a monitor can move the Dock or rearrange windows.** The following
commands explicitly add one. The first command opens an interactive viewer.
The others run unattended. They share the current login and require Screen
Recording and Accessibility. They never connect to Simulator or boot a VM.

```sh
mbt display --background --virtual-display
mbt display --background --virtual-display --check
mbt display --background --virtual-display --script Examples/background.json
Scripts/check-background.py "/Users/Shared/Mac Build Tools.app"
```

The display touches the existing desktop at one corner, so there is no
shared edge for the pointer to cross. macOS can still see the display.
Mac Build Tools checks the layout and streams only the DesktopProbe process.
Closing the viewer releases the display and deletes the workspace.

DesktopProbe.app reads `MBT_DISPLAY_ID` before showing its window
and avoids activation. Mac Build Tools edits its text field and presses its
button through Accessibility. The automated checks stop if the foreground
app changes or the pointer leaves the original displays. They report if
the pointer moved on those displays, including when you moved it yourself.

The Python script builds a macOS XCUITest that attaches to that exact
running app and verifies its controls and result. macOS may ask for UI
Automation permission on first use, interrupting the check. The observer
does not launch or activate the target or synthesize input. The normal
XCUITest that clicks and types still requires a separate desktop. This
experiment applies only to the cooperating probe. Other apps can take focus.

## Extended display for standalone Mac apps

Run `mbt display --extended` to create a monitor that your physical
pointer **can** enter. Only use this mode when that is acceptable.
Allow Screen Recording and Accessibility for the launching app. Mac Build Tools
creates a 1440 × 900 virtual monitor with a plain background and a native test
app. Click a field in the video and type directly. The inline editor supports
selection, backspace, arrow keys and paste. Edits update the target field
through Accessibility. Press Return in a single-line field to request the
default button, or click **Confirm**. Escape releases input, as does switching
away from the viewer.

The viewer uses the local pointer. The video layer draws the latest complete
ScreenCaptureKit surface at up to 60 fps and skips superseded frames. See
[Apple’s capture example](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos).
Drag a title bar
to move its window or drag a supported slider to adjust it. Right-click
requests an accessible context menu. Scrolling and keys outside text fields
depend on the target app accepting background input. No global input monitor
or pointer capture is used.

**Open app…** launches the selected native executable in the viewer's disposable
project with your developer profile. Choose a trusted test build that is not
running. Mac Build Tools places windows and sends Accessibility actions only to
the child it launched. Switching apps stops that child and keeps the files.
**Stop & delete** stops the app and shell and removes the workspace. Closing
the viewer also releases the monitor.

## Browse files and generate test data

Choose **Project** in **Files**, open **Shell** from the Dock, then click
**Insert example** and **Run**. Select `sample.txt` to see its contents.
On the extended display, use the **Files & Scripts** sidebar instead.
The browser is built into the viewer and uses no Finder windows.

- Choose **Project**, **Home** or **Temp**, then click folders to browse. Press
  Shift-Command-G to jump to a folder such as `~/Documents`, `/project/fixtures`
  or a full session path printed by a tool. The copy button copies the full
  path. The browser skips links and previews up to 64 KiB of text.
- **Import…** copies a file or directory into the folder on screen. Folder
  imports include hidden files. Choose a script, inspect it and click
  **Use in shell** to prepare a command. Review it before running.
- **Run** or Command-Return in the editor runs the script in a fresh noninteractive
  `/bin/sh` in the displayed folder. **Stop** interrupts the command. The
  editor shows command output and exit status. Shell variables and `cd`
  changes last for one run. Background jobs in the same process group end with
  the shell. Files last for the desktop session.

The managed test app starts in the project folder. The shell and app receive the same
`MBT_PROJECT`, `HOME` and `TMPDIR`. To generate fixtures from any
folder, run

```sh
mkdir -p "$MBT_PROJECT/fixtures"
printf 'Hello\n' > "$MBT_PROJECT/fixtures/greeting.txt"
```

Use trusted scripts only. The write filter applies to the app, imports and
commands. They can still read host files and use the network and shared macOS
services. Finder and other apps opened through system services can act on the
real desktop.

## Run a test command in a disposable Mac

Use the CLI inside a packaged Mac Build Tools.app. No service needs
to stay running. Check what is installed before choosing a download.

```sh
mbt vm status
mbt vm install-tart
mbt vm folder ~/VMs
mbt vm install-template
mbt vm status --require-ready
```

Each install is optional. A standard Tart installation or an existing template
can be reused. The Tart installer verifies the pinned archive and signature
and puts the app under `~/Library/Application Support/MacBuildTools/Tools`.
Template preparation requires Xcode, macOS 27 on Apple silicon, about 135 GB
free and a 70.27 GB download. It creates the compact, read-only image at
`readonly.nosync` in your VM folder. Older installations using
`Xcode-27.3.nosync` are recognized. It never replaces an existing image.

From a trusted Git project's root, run one command per guest.

```sh
mbt vm run -- swift test
mbt vm run --window -- /bin/zsh -fc \
  'xcodebuild test -scheme Demo -destination platform=macOS -parallel-testing-enabled NO -resultBundlePath "$MBT_TEST_RESULTS"'
```

The test sees tracked files and non-ignored new files, including local changes.
Git metadata, ignored files, host credentials and tool caches stay behind.
Keep secrets out of the transferred files. Submodules and symlinks outside the
project are unsupported. The guest is offline, so supply dependencies ahead of
time. The base includes the SDK. Add the optional [simulator runtime](#simulator-templates)
for iOS tests. Use `--image /absolute/path/to/name.nosync` to choose
another read-only template with automatic login and the Tart Guest Agent.


For a project that needs local build tools, build an export on your Mac and
send only the resulting bundle. Use the same Xcode version on both sides.

```sh
xcodebuild build-for-testing -scheme Demo -destination platform=macOS \
  -testProductsPath "$PWD/Demo.xctestproducts"
mbt vm run --products "$PWD/Demo.xctestproducts" -- -destination platform=macOS
```

Each run queues for a fresh guest with four virtual CPUs and its own
1440 × 900 desktop. Mac tests use 4 GiB, simulator templates use 8 GiB.
Cold boots with iOS 27.3 sometimes stalled at 6–7 GiB. Use a smaller
allocation only after testing the chosen image and suite.
The default is headless. There are no shared folders, clipboard or network
connection. The command runs from the copied project root and its exit status goes back to the
caller. Use `--timeout 1800` for a longer command or `--memory-gib 8` to
change guest memory for one job (4–16 GiB). Mac Build Tools copies a
`$MBT_TEST_RESULTS` bundle back to `~/Library/Logs/MacBuildTools/Tests/`
and removes the guest, including on failure. An export run with `--products`
must report at least one passing test in the result bundle. It never retries
on the host.

## Simulator templates

For a prepared Xcode base, run `mbt vm install-runtime` once.
This is an explicit download inside a fresh setup VM. Only this step needs
guest networking. It receives no project, folder share or host credentials.
If you already have an Xcode export, use the offline command instead.

```sh
mbt vm install-runtime --from /path/to/iphonesimulator_27.3_24C64.exportedBundle
```

The offline installer shares a read-only snapshot of just that export with
the setup VM. Avoid downloading a runtime through the host's Xcode if the
host must stay unchanged. Even a download with an export path can register
the runtime on the downloading Mac.

Both ways create `iOS.nosync` in your VM folder. The compressed
base and Xcode use APFS clones. iOS 27.3 adds about 9.2 GB on disk. Neither
command overwrites an existing template. Each launch clones the runtime
layer and NVRAM into a new session. Choose **iOS** in **Isolated Mac** to
use Finder and the guest keyboard and mouse. To run an offline project
directly, use its own scheme and a destination available in the guest.

```sh
ios="$(mbt vm folder)/iOS.nosync"
mbt vm status --image "$ios" --require-ready
mbt vm run --image "$ios" --timeout 1800 -- /bin/zsh -fc \
  'xcodebuild test -scheme Demo -destination "platform=iOS Simulator,name=iPhone 18 Pro" -parallel-testing-enabled NO -resultBundlePath "$MBT_TEST_RESULTS"'
```

Use `--window` before `--` to watch the guest. For a local build, export
with `-destination 'generic/platform=iOS Simulator'` and pass `--products`
as above. The actual device is resolved by Xcode in the guest. The
installer also accepts `--platform tvOS`, `watchOS` or `visionOS`. These
create separate templates. Device pairing, hardware and runtime requirements
vary by platform. Only iOS has been verified here.

## Isolated agent desktop

For MCP clients, run the following command over standard input
and output, using the absolute path to the installed executable.

```sh
mbt vm agent --root /absolute/path/to/project --window
```

Omit `--window` to stay headless. Use `--image` to select a prepared guest.
The MCP client stays on the host. These tools work only in the guest.
The first command or screenshot boots a new Mac and copies the selected
Git project, including tracked edits and unignored new files. Keep
secrets out of these files. No changes sync back to your worktree.

* `desktop_status` reports whether a session is active without booting one.
* `desktop_run` takes an `argv` array such as `["python3","-m","unittest","discover"]`.
  Commands start in the same guest project and see its files and running apps.
  The agent receives the last 64 KiB of command output and the exit status.
* `desktop_screenshot` returns one 1440 × 900 JPEG on demand.
  Take a screenshot before sending input. Coordinates start at the top left.
* `desktop_click` takes `x`, `y` and an optional `button` of `left`, `right`
  or `double`. `desktop_drag` moves from `x`, `y` to `endX`, `endY`.
  `desktop_scroll` takes `x`, `y` and a pixel `delta` (positive scrolls up).
* `desktop_key` takes a `key` such as `return` or `cmd+shift+g`.
  `desktop_type` types up to 1024 characters of Unicode `text` without
  using a clipboard. Set `mode` to `paste` for up to 8192 characters through
  the guest's private clipboard in apps that support Command-V.
* `desktop_discard` removes the session. Another run takes a new snapshot.

The first graphical action compiles a small Swift helper inside the guest.
It needs Xcode, a logged-in Mac desktop and the guest's screen capture
and input permissions. You can also use the optional window yourself.
These controls operate the Mac desktop. Use Xcode tests for iOS apps.
Disconnecting or leaving the desktop idle for five minutes releases the guest.
Each active desktop holds the same low-memory slot as a test job. Discard it
when done so another session can start. The older `mbt mcp` command
works in the host login and shares host services.

## Disposable macOS VM probe

The optional [VM runner](Scripts/vm_probe.py) builds the sample DesktopProbe
on an Apple silicon host. Only the disposable macOS guest runs the UI test.
The runner has no fallback to the host desktop. It does not add a host login,
install a VM image or change the dashboard.

Use Xcode and Python 3 on the host. To export the test products alone, run

```sh
Scripts/vm_probe.py --build-only
```

For the full test, put [Tart](https://github.com/openai/tart) on your PATH.
Tart is a separate dependency with its own license. Prepare a trusted local
macOS VM once, with automatic login, a [Tart Guest Agent](https://github.com/openai/tart-guest-agent)
running in the desktop session, UI testing permissions, and the same Xcode
build as the host. Finish Xcode setup in the guest and shut it down. Replace
`my-test-mac` with the stopped VM's local name.

```sh
Scripts/vm_probe.py --base my-test-mac
# Or use an image folder from the library in a temporary Tart home
Scripts/vm_probe.py --image "$(mbt vm folder)/readonly.nosync" --low-memory
```

To build and test the sample entirely inside the offline guest, add
`--build-in-guest`. The probe transfers only the app and UI test sources,
project file, and shared Mac scheme. The guest's Xcode performs ad hoc
signing with an empty development team. The build directory disappears
with the guest. The host still needs `xcresulttool` to check the result.
This option uses the installed guest Xcode and cannot be combined with
`--share-xcode`. No GitHub Actions runner or Apple Account is needed.

Pass `--window` to watch the real XCUITest inside Tart’s VM window. That
window can accept focus. With no flag, the guest runs headlessly. Each call
clones the base and gives the clone 4 GiB and two CPUs with no network route,
clipboard, audio or USB passthrough.
By default the guest agent receives the compiled products. The runner saves the
`.xcresult` beside them under `.build/vm-probe.*/` and checks for one passing
test and zero failures. It stops and deletes its clone on completion, failure
or cancellation. A forced kill can leave a clone named `mc-probe-…`.

Use `--low-memory` to run one VM job at a time. The probe waits for other
Mac Build Tools VM probes under the same host login before it builds anything.
Queued jobs have no clone or staged Xcode. Normal jobs can still run together
when no low-memory job holds the lock. This limits overlap across checkouts
while leaving the per-guest memory setting alone. Other VM applications run
independently.

By default the guest has no host folder share. The experimental
`--share-xcode` option stages the selected Xcode app without its App Store
receipt and exposes just that directory read-only. This still needs a guest
with compatible developer components and completed first-launch setup.
It does not install Xcode components or accept licenses in the guest.
The probe exercises the macOS app only.

### Measure virtual hardware overhead

On Apple silicon with macOS 27 and Xcode 27 or later, compare two blank
virtual Macs running together and one at a time.

```sh
Scripts/vm_probe.py --measure
Scripts/vm_probe.py --measure --low-memory
```

The measurement uses Apple's Virtualization framework and DiskImageKit
directly. It fetches Apple's restore metadata, creates a temporary sparse
64 GiB disk, then gives each virtual Mac a private writable layer over the
read-only base. It needs neither Tart nor a macOS download. The script
removes the disks and the temporary signed helper when it exits normally.

Disk usage measures allocated file blocks. Memory is a sample of the new
Virtualization VM helper processes while running and paused. The sample
excludes the controller, other services and any actual guest workload.
A blank virtual Mac has no macOS desktop, Xcode or Simulator. Use a bootable
base for a real UI test.

## Scripted UI tests

These commands also create a system-visible extended display. From this
checkout, with the required permissions already granted, run

```sh
mbt display --check
mbt display --script Examples/display.json
mbt display --script Examples/generate-files.json
mbt display --app /path/to/YourTestBuild.app --script your-test.json
```

The first three commands use the bundled test app. Scripted runs have no viewer
window. See [the input example](Examples/display.json) or [the file generation
example](Examples/generate-files.json). The latter creates a fixture, exercises
the UI, then checks the file. Only run trusted JSON files. A `run` step executes
shell code in the project after the first window is ready. A nonzero exit or
timeout stops the test and removes the workspace.
Coordinates are points relative to the top left of the first accessible window,
including its title bar. A script must contain at least one assertion.

| Action | Parameters | Behavior |
| --- | --- | --- |
| click | x, y | Select an editable field or request an Accessibility press |
| text | value | Replace the selected field's value and check it |
| run | value, optional milliseconds | Run a shell command with a 30 s default timeout, 1 to 300,000 ms allowed |
| wait | milliseconds | Pause for 1 to 30,000 ms |
| expect | x, y, value | Compare the control's Accessibility value with a string |

A missing permission, unsupported action or failed assertion exits with a
nonzero status. The test reports whether the foreground app and pointer
position matched before and after. You can keep working during the run.
A change in position alone does not identify which input device caused it.

This is a shared login. No event is posted to the system pointer or keyboard.
It uses process-scoped Accessibility actions and targeted keyboard and scroll
events. Canvas controls, secure fields, system shortcuts, cross-app drags and
arbitrary XCUITest input are outside its scope.
Native apps may show a window on your screen before placement, activate
themselves or communicate with host services. Mac Build Tools stops the run
if it observes the child in front or cannot place a window. This is a
best-effort check. A transient focus change can still interrupt you. The
monitor uses undocumented CoreGraphics APIs and remains an extension of your
desktop. A user can physically move a pointer or window onto it. Capture
stops if the monitor becomes primary or mirrored.

### Related open source

[Cua Driver](https://github.com/trycua/cua/tree/main/libs/cua-driver) documents
background app automation. [SpaceO](https://github.com/ParthJadhav/SpaceO) and
[Agent Screen](https://github.com/Fanzzzd/agent-screen) illustrate virtual
monitors with targeted input and describe focus limitations. [FreeDock](https://github.com/Rubyherp/FreeDock)
shows independent launchers on macOS. [ThanasOS](https://github.com/Thanas-R/Thanas-OS)
and [macos-web](https://github.com/StarKnightt/macos-web) explore desktop
interactions in a browser. Mac Build Tools uses its own SwiftUI and AppKit
implementation and has no runtime dependency on these projects.

## Agents and compatibility

Configure a trusted MCP client with the executable and arguments
`["mcp", "--root", "/absolute/path/to/project"]`. Available tools are
`mbt_status`, `mbt_run` (an `argv` array) and
`mbt_demo`. The server returns the last 64 KiB of output.

The previous worker protocol is retained for explicit legacy CLI use only.
There is no default worker account. The dashboard and MCP server never select
one. Legacy test and desktop commands refuse to send UI automation to your
active login.

## Development

```sh
swift test
python3 -B -m unittest discover -s Tests -p 'test_*.py'
Tests/smoke.sh
app="$(Scripts/package.sh | tail -1)"
MBT_TEST_PLUGINS="$app/Contents/PlugIns" swift test
```

To verify the agent tools against a real AppKit form, prepare the Mac
template and run this opt-in check. It creates a temporary Git project,
starts a headless guest and confirms the submitted text stays in that guest.

```sh
MBT_TEST_VM_CLI="$app/Contents/MacOS/MacBuildTools" \
  python3 -B -m unittest Tests.test_guest_ui.LiveDesktopTests
```

To check a project automation with an iOS template, run this opt-in test.
It copies the sample MobileProbe project, builds it in a fresh offline Mac,
runs its UI test there and validates the exported Xcode result bundle.

```sh
MBT_TEST_IOS_CLI="$app/Contents/MacOS/MacBuildTools" \
  python3 -B -m unittest Tests.test_vm_cli.LiveMobileTests
```

[MIT license](LICENSE)

## Updates

Signed Mac Build Tools releases look for updates every hour while the app
runs, install them and restart by themselves. The restart waits for running
jobs, cache preparation, VMs and active sessions to end, and until nobody is
using the window. The app comes back in the menu bar. Use **Mac Build Tools →
Check for Updates…** to check now. **Automatically Check for Updates** and
**Automatically Install Updates** in the same menu turn this off. CLI commands
never start the updater.

Versions before 0.3.1 need a one-time manual upgrade. Version 0.3.6 moves the settings, pairings, results and
caches of earlier versions to their new names when it first opens. VM images stay where they are. Local builds
offer **View Releases…** and do not check for updates.

## Package a release

Build on Apple Silicon. From the repository root, choose a new output folder.
The local command produces an ad hoc signed DMG and ZIP with the CLI in both,
plus SHA256SUMS and release.json.

```sh
set -o pipefail
app=$(Scripts/package.sh | tail -1)
Scripts/release.sh --local "$app" .build/distribution-local
```

For distribution, use a Developer ID Application identity in the signing
Mac's keychain and an existing notarytool profile. Use the existing Sparkle key in the
signing Mac’s Keychain. Verify its public key matches `SUPublicEDKey` in
Scripts/package.sh before signing. The release script rejects a mismatch.

```sh
.build/artifacts/sparkle/Sparkle/bin/generate_keys --account org.testrelay.desktop -p
```

Increment both CFBundleVersion and CFBundleShortVersionString in
Scripts/package.sh for each new release and rebuild the app. The build number
determines whether Sparkle offers the update.

```sh
SIGNING_IDENTITY='Developer ID Application: YOUR NAME (TEAMID)' \
NOTARY_PROFILE='YOUR_PROFILE' \
Scripts/release.sh --sign "$app" .build/distribution-signed
```

Alternatively, set NOTARY_KEY to an App Store Connect API key file path
and provide API_KEY_ID and API_ISSUER_ID instead of NOTARY_PROFILE.
Keep the key outside the repository. The script signs the helper, test
bundle and app, submits the app and DMG to Apple and staples both tickets.
Only publish the files after the script succeeds. Check the distribution
field in release.json and run `shasum -a 256 -c SHA256SUMS` in the output
folder before publishing.

The signed release also contains a signed `appcast.xml`. Publish it unchanged
alongside the ZIP, DMG, checksums and release.json in the same GitHub release.
Use the tag `v<CFBundleShortVersionString>` and mark the release as Latest.
The feed points to the versioned ZIP. Replacing the ZIP or editing the feed
requires signing again. Never publish the private signing key.

## Startup and display

Open the gear in the dashboard for **Startup and display**. Launch at
login uses macOS Login Items and starts the app after sign-in. It never
enables sharing automatically. Install the app in Applications before
registering it. Approve the item in System Settings if prompted.

These CLI examples start the app. Choose at most one sleep flag. The CLI
display override lasts for this process, while the setting in the app
persists. Login registration persists until disabled.

```sh
mbt app --launch-at-login --keep-mac-awake
mbt app --no-launch-at-login
mbt app --menu-bar --keep-awake
mbt app --dim-display
mbt app --allow-sleep
```

- **Keep Mac awake** lets the display sleep. This works for headless Tart.
- **Keep display awake** requests that macOS avoid idle system and display sleep.
- **Dim display** keeps the display awake and covers all screens with a dark
  overlay after 30 seconds of inactivity. Move the mouse to remove it.
  The overlay can appear in screenshots. It doesn't change hardware brightness
  or block input. The first click or key still reaches the active app.
- **Allow sleep** uses system defaults. Network sharing independently keeps
  the Mac awake until sharing stops.

The app never unlocks a session, stores a login password or changes lock
settings. Use an unlocked desktop for native UI tests.
