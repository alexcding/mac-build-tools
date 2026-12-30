# Mac Build Tools

Use **Build Cache** to reuse Swift packages across Git worktrees or **Test Runner** to run disposable tests. The bundled CLI is `mbt`. Existing `testrelay` commands still work.

Run Xcode tests on a spare Mac while you keep working. The spare Mac handles
the build, Simulator windows and UI automation. Your terminal gets the test
status and an `.xcresult` bundle you can open in Xcode.

### Build Cache

Open **Build Cache → Add Project…** and choose a trusted Xcode project or workspace
in your main Git checkout after Xcode has resolved its packages. Mac Build Tools prepares
linked Git worktrees with identical shared `Package.resolved` files. Use **Prepare
Now** before opening a new worktree in Xcode, or enable automatic checks every
20 seconds while Mac Build Tools runs. No test, VM or remote setup is required.

Add a multi-project `.xcworkspace` once when building from that workspace. Xcode
uses its shared package graph. A project opened separately has its own graph.
**Import Folder** lists projects and workspaces with shared lockfiles in main
Git checkouts for a one-time bulk import. Review the list before adding it.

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

### Test environments

Under **Test Runner**, select **Local Mac** or **Tart VM** to set the default for local
`mbt test` jobs. Turn on **Remote Access** to share the selected environment with
paired Macs. Turn it off before changing environments.

| Environment | Where tests run | What you need |
| --- | --- | --- |
| Local Mac | The signed-in desktop with temporary build folders | Installed Xcode |
| Tart VM | A disposable offline Mac with its own desktop | Apple silicon, macOS 27 and a prepared template |

The environment selector and unified CLI require 0.3.1 or newer. For
[0.3.0](https://github.com/alexcding/mac-test-relay/blob/v0.3.0/NETWORK-RUNNER.md),
use the original network commands.

## Get started

### 1. Install Mac Build Tools

Build the preview from source using the steps below. The [previous TestRelay release](https://github.com/alexcding/mac-test-relay/releases/latest) uses the old name and CLI.

Install Xcode 16 or later on the spare Mac. The sending Mac needs Git
and Xcode Command Line Tools.

#### Build from source

Use macOS 14 or later, an APFS volume and Xcode 16 or later with Swift 6.

```sh
git clone https://github.com/alexcding/mac-test-relay.git
cd mac-test-relay
Scripts/package.sh
```

Copy the **Mac Build Tools.app** printed on the last line to Applications on
each Mac you plan to use. The local build is ad hoc signed.

### 2. Run locally or set up a spare Mac

In **Test Runner**, choose **Local Mac** or **Tart VM**. If the Tart template is missing, the
app offers a download of about 70 GB. You can add files and folders from
your home directory under **Local Mac** and use **Test Isolation** to
verify the disposable folders and clones. See [Disposable Locations](GUIDE.md#disposable-locations).
Tart discards the whole VM and receives no additional local folders.

Keep using your usual terminal or automation tool. Ordinary shell commands
run wherever you launch them. Only Mac Build Tools submissions use the picker.

To run an Xcode scheme locally from a Git root, use the bundled CLI.

```sh
export PATH="/Applications/Mac Build Tools.app/Contents/MacOS:$PATH"
# Use the environment selected in the app
mbt test --project Demo.xcodeproj --scheme DemoMac

# Override the selection for one run
mbt test --engine mac --project Demo.xcodeproj --scheme DemoMac
mbt test --engine tart --project Demo.xcodeproj --scheme DemoMac
```

For network use, select the environment on the spare Mac before sharing.

Open Xcode once. For native macOS UI tests, keep the Mac signed in and
unlocked. For iOS, select Tart VM and set up its iOS template. Turn on
**Remote Access**, confirm **Start sharing**, then choose **Paired Macs →
New invitation → Copy invitation**. Transfer the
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
For iOS, choose a model available inside the Tart VM.

```sh
# macOS
mbt test --host mini --project Demo.xcodeproj --scheme DemoMac

# iOS Simulator
mbt test --host mini --engine tart --project Demo.xcworkspace --scheme DemoMobile --ios "iPhone 16 Pro"
```

The snapshot includes tracked edits and unignored new files. Check for
secrets before sending it. Results go to
`~/Library/Developer/TestRelay/Results/` on the sending Mac.

## What gets cleaned up

Each host runs one job at a time. Other clients queue. Every job gets a
temporary project copy, home directory, DerivedData and package caches.
iOS jobs require a disposable Tart VM. Local Mac rejects iOS jobs. The runner
never creates, erases or selects a host simulator for these jobs.

**Only pair trusted clients and run trusted projects.** In Local Mac mode a paired client can
run code as the signed-in user. Native jobs share the host desktop, Keychain
access and installed tools. Changes outside the job folders can persist.
For a separate macOS guest, see the [optional VM workflow](GUIDE.md#run-a-test-command-in-a-disposable-mac).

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
