# Mac Build Tools

Claude and Codex work on your Mac while another one runs their tests and opens their apps. **Build Cache** reuses Swift packages across Git worktrees, and **Tart VM** is for disposable tests. The bundled CLI is `mbt`.

Run Xcode tests on a spare Mac while you keep working. The spare Mac handles
the build, Simulator windows and UI automation. Your terminal gets the test
status and an `.xcresult` bundle you can open in Xcode.

### Build Cache

Open **Build Cache → Add → Add Project…** and choose a trusted Xcode project or workspace
in your main Git checkout after Xcode has resolved its packages. Mac Build Tools prepares
linked Git worktrees with identical shared `Package.resolved` files. Use **Prepare
Now** before opening a new worktree in Xcode, or enable automatic checks every
20 seconds while Mac Build Tools runs. No test, VM or remote setup is required.

Add a multi-project `.xcworkspace` once when building from that workspace. Xcode
uses its shared package graph. A project opened separately has its own graph.
**Add → Import Folder…** lists projects and workspaces with shared lockfiles in main
Git checkouts for a one-time bulk import. Review the list before adding it.

Click a project to see its worktrees as branches. Filled squares are packages
already in place. **Why?** names the packages whose versions differ. Right-click
a project to remove it from the list.

**Build Cache → Xcode & CI** offers settings to copy into your Xcode build
configuration. Mac Build Tools never edits the project or global Xcode preferences.
Package preparation works with Xcode directly. The compiler switches, cross-worktree
path mapping and compiler statistics apply to commands run through `mbt xcodebuild`.

For Terminal or CI, put the bundled CLI on your path and pass your usual build arguments.

```sh
export PATH="/Applications/Mac Build Tools.app/Contents/MacOS:$PATH"
mbt xcodebuild -workspace App.xcworkspace -scheme App -configuration Debug build
mbt cache stats
```

A CI runner can name the main checkout instead of registering it in the app.
The worktree must belong to that checkout. Use the same project or workspace
at the same relative path in each checkout. Run the following in the worktree.

```sh
mbt cache prepare --from /path/to/main/App.xcworkspace App.xcworkspace
mbt xcodebuild --from /path/to/main/App.xcworkspace --map-paths \
  -workspace App.xcworkspace -scheme App -configuration Debug build
```

- **Package snapshots** use APFS and Xcode’s default Derived Data location. They
  require matching shared lockfiles and clean Git packages. Ignored files also
  disqualify a checkout. Existing destination folders are left alone. The build
  command continues with normal resolution on a miss. Xcode may need the network.
- **Clear Cache** or `mbt cache clear` removes only Mac Build Tools snapshots.
  Oldest snapshots expire first above 5 GiB of logical size. APFS shares unchanged
  blocks, so deleting snapshots can free less space than the displayed size.
- **Compilation caching** is on by default for the wrapper. Explicit command-line
  build settings take priority. The app reports the latest successful verbose build
  or test with diagnostic remarks. Quiet and JSON output skip reporting.
- **Cross-worktree reuse** is opt-in. Use the switch or `--map-paths` with an
  explicit project or workspace and `-configuration Debug` on Xcode 27.3 or later.
  Paths containing spaces and custom prefix arguments skip mapping. Use standard
  build locations or specify `-derivedDataPath`. Mapped paths may change how
  debuggers locate source files. Xcode still validates and links compiler outputs.

Use `mbt cache prepare PATH` to prepare a single registered worktree, or add
`--automatic` before the path to respect the background preparation switch.
Removing a project stops checks without deleting Xcode files. Disposable test
jobs keep their existing isolated storage.

### Another Mac for the heavy work

Claude Code and Codex keep working on your Mac. The full tests they run and the Mac apps they open use another one, and you see them here.

1. On the other Mac, open Mac Build Tools and choose **Settings → Invite a Mac**. Copy the invitation.
2. On your Mac, choose **Add a Mac** and paste it.
3. Turn on **Use mini**, at the top of the window or in the menu bar menu.

While the switch is on, an agent about to run a full Xcode test suite, UI tests or a Mac app it built is told to use the other Mac instead. Builds,
`swift test` and a few named unit tests stay on this Mac, and so does everything you start yourself, such as Run in Xcode. A test behind `make` or a
script is found too, if its commands can be read there. iPhone and iPad apps open on a simulator made for them there, with `--ios`. While it is off, agents work as if this app
weren't installed.

The arrow beside the name chooses the Mac, and whether **Tests**, **Apps** or both go there. **Show Hook Changes**, or `mbt agents --show`, shows
every line the switch adds: one hook in `~/.claude/settings.json` and `~/.codex/hooks.json`, and a short skill named `mac-build-tools` for each. Turning
it off removes only those. Restart sessions that are already open. Codex asks you to trust the hook first. To let an agent run something here once,
tell it to put `MBT_LOCAL=1` before the command.

The app stays in the menu bar. Its Dock icon is there only while a window is open: close the window and it keeps working. **Quit** in the menu ends it.
With **Settings → Open at login** it starts without a window.

### Projects

A project appears in the list by itself the first time its work is sent. All worktrees of a repository are one project. Its page shows the tests while they run, which of them
failed, or the open app: how it was built first, and with **Show App** the app itself, live, which you use as if it were open here. No video is sent
before that. An iPhone or iPad has Home, Screenshot and Rotate
under it, as in Device Hub, and the button at the top (⌃⌘S) leaves only the app, in a window of its size. Choosing an open app in the menu bar menu shows it that way too. A Mac app
and its window here have one size: resize the window and the app on the other Mac resizes, if it can. The column on the right tells of the video, the build and the other Mac. The **…** menu keeps this project's tests or apps on this Mac. **Remove Project** there deletes its results, and its copy and
builds on the other Mac. Your repository is not touched.

`mbt test` and `mbt run --project App.xcodeproj --scheme App` do the same from Terminal, and `mbt agents` the same as the switch. The other Mac needs
Screen Recording allowed for Mac Build Tools to show an app, and Accessibility for clicking and typing. It asks for both once a Mac is paired to use it. Only the app's own
windows are sent, and input goes to that app alone.

### Test environments

Any Mac can use others, be used by them, or both. A Mac takes connections only while another Mac is paired to use it, or for the five minutes of an
invitation. **Settings → Macs that can use this one** lists them. Remove the last one and it stops listening. Their code runs as you and can reach your
files, so invite only Macs you trust. Quit the app to pause them all.

While **Use mini** is on with **Tests**, plain `mbt test` goes there too. If you chose a Mac for it before 0.3.7, that stands until you use the switch. `--host NAME` and `--local` choose for one run. The Xcode project never changes.

**Test in this VM for other Macs**, under **Tart VM**, runs their tests in a new VM instead. iOS tests run on either, on a simulator made for the test.
macOS tests use the VM when it is on, unless the sender adds `--environment mac`. It is then also where `mbt test --local` runs.

On a Mac that only works for others, the list shows what they sent. Tests in this Mac's own Tart VM are on its page, with
the live screen about 20 seconds after you open the run. A paired Mac
reports its step and tests as they run when both Macs have 0.3.2 or newer, and sends its results at the end. The last 50 runs, and the last one of each project, are
kept in a private folder on this Mac.

| Environment | Where tests run | What you need |
| --- | --- | --- |
| This Mac | The signed-in desktop with temporary build folders | Installed Xcode |
| Tart VM | A disposable offline Mac with its own desktop | Apple silicon, macOS 27 and a prepared template |

The unified CLI requires 0.3.1 or newer. In 0.3.1 `--environment` is called `--engine`, which still works. For
[0.3.0](https://github.com/alexcding/mac-build-tools/blob/v0.3.0/NETWORK-RUNNER.md),
use the original network commands.

## Get started

### 1. Install Mac Build Tools

Download the DMG from the [latest release](https://github.com/alexcding/mac-build-tools/releases/latest)
on an Apple silicon Mac with macOS 14 or later, and drag **Mac Build Tools** to Applications. To run tests on a
spare Mac, install it on both. Updates arrive through **Mac Build Tools → Check for Updates…**.

Install Xcode 16 or later on the spare Mac. The sending Mac needs Git
and Xcode Command Line Tools.

#### Build from source

Use macOS 14 or later, an APFS volume and Xcode 16 or later with Swift 6.

```sh
git clone https://github.com/alexcding/mac-build-tools.git
cd mac-build-tools
Scripts/package.sh
```

Copy the **Mac Build Tools.app** printed on the last line to Applications on
each Mac you plan to use. The local build is ad hoc signed.

### 2. Run locally or set up a spare Mac

To test in a VM, choose **Tart VM**. If the Tart template is missing, the
app offers a download of about 70 GB. Once a Mac is paired you can add files and folders from
your home directory with **Settings → Test Folders** and use **Test Isolation** to
verify the disposable folders and clones. See [Disposable Locations](GUIDE.md#disposable-locations).
Tart discards the whole VM and receives no additional local folders.

**Tart VM** first asks where to keep VM images, and uses no folder until you choose one. Pick one on this Mac’s own disk,
as each image can take 90 GB or more. `mbt vm folder FOLDER` does the same.
**VM images** then lists what is there. Choose one and
press play to run a private copy right on the page. The first run also saves a picture of its
desktop, shown until the next one. While it runs, **Full Screen** and **Stop** are on the
right. Stopping deletes that copy. One VM runs at a time, so tests in a VM wait until you stop it.
**Add** clones a shut-down Tart Mac from this disk into your VM folder and leaves the
original as it is. The image needs Xcode, automatic login and the Tart Guest Agent.
Choose **Use for macOS Tests** to run macOS tests in it. iOS tests use the prepared iOS image.

Keep using your usual terminal or automation tool. Ordinary shell commands
run wherever you launch them. Only Mac Build Tools submissions use the picker.

To run an Xcode scheme locally from a Git root, use the bundled CLI.

```sh
export PATH="/Applications/Mac Build Tools.app/Contents/MacOS:$PATH"
# Use the environment selected in the app
mbt test --project Demo.xcodeproj --scheme DemoMac

# Override the selection for one run
mbt test --environment mac --project Demo.xcodeproj --scheme DemoMac
mbt test --environment tart --project Demo.xcodeproj --scheme DemoMac
```

Open Xcode once. For native macOS UI tests, keep the Mac signed in and
unlocked. For iOS, install that iOS version in Xcode, or set up the Tart VM's iOS template. Then choose
**Settings → Invite a Mac → Copy Invitation**. Transfer the
invitation privately. It expires in five minutes and works once.

### 3. Pair from your development Mac

On the same trusted network, open Terminal and run

```sh
export PATH="/Applications/Mac Build Tools.app/Contents/MacOS:$PATH"
mbt hosts
mbt pair mini
```

Paste the invitation at the prompt. You can choose any local name in place
of `mini`.

### 4. Send a test run

From the root of a Git checkout, substitute your project and shared scheme.
For iOS, choose a model available on the Mac or in the Tart VM that runs it.

```sh
# macOS
mbt test --host mini --project Demo.xcodeproj --scheme DemoMac

# iOS Simulator
mbt test --host mini --environment tart --project Demo.xcworkspace --scheme DemoMobile --ios "iPhone 18 Pro"
```

The snapshot includes tracked edits and unignored new files. Check for
secrets before sending it. Results go to
`~/Library/Developer/MacBuildTools/Results/` on the sending Mac.

## What gets cleaned up

Each host runs as many jobs at once as **Runs at once** says: one for each 8 GB of memory, up to 4, unless you change it. Others queue. Every job gets a
temporary project copy, home directory, DerivedData and package caches.
Outside a VM an iOS test gets a simulator made for it, which is deleted when the test
ends, fails or is stopped. Your own simulators are never used, erased or changed.

**Only pair trusted clients and run trusted projects.** A paired client can
run code as the signed-in user. Native jobs share the host desktop, Keychain
access and installed tools. Changes outside the job folders can persist.
For a separate macOS guest, see the [optional VM workflow](GUIDE.md#run-a-test-command-in-a-disposable-mac).

- [Roles, options and status of a paired Mac](NETWORK-RUNNER.md#roles)
- [Network setup, build locations, cleanup and limits](NETWORK-RUNNER.md)
- [Local workspaces, desktop tools, VM setup and MCP](GUIDE.md)

## Development

```sh
swift test
/usr/bin/python3 -B -m unittest discover -s Tests -p 'test_*.py'
Tests/smoke.sh
```

Some integration tests require a packaged app or prepared guest image.

## License

[MIT](LICENSE)
