# TestRelay

Run Xcode tests on a spare Mac while you keep working. The spare Mac handles
the build, Simulator windows and UI automation. Your terminal gets the test
status and an `.xcresult` bundle you can open in Xcode.

Select **Local Mac** or **Tart VM** to set the default for local
`testrelay test` jobs. Turn on **Remote Access** to share the selected environment with
paired Macs. Turn it off before changing environments.

| Environment | Where tests run | What you need |
| --- | --- | --- |
| Local Mac | The signed-in desktop with temporary build folders | Installed Xcode |
| Tart VM | A disposable offline Mac with its own desktop | Apple silicon, macOS 27 and a prepared template |

The environment selector and unified CLI require 0.3.1 or newer. For
[0.3.0](https://github.com/alexcding/mac-test-relay/blob/v0.3.0/NETWORK-RUNNER.md),
use the original network commands.

## Get started

### 1. Install TestRelay

[Download TestRelay for Apple Silicon](https://github.com/alexcding/mac-test-relay/releases/latest)
on macOS 14 or later. Open the DMG and drag **TestRelay** to Applications
on both Macs. The ZIP contains the same app. The CLI comes bundled with it.

Install Xcode 16 or later on the spare Mac. The sending Mac needs Git
and Xcode Command Line Tools.

<details>
<summary>Build from source</summary>


Use macOS 14 or later, an APFS volume and Xcode 16 or later with Swift 6.

```sh
git clone https://github.com/alexcding/mac-test-relay.git
cd mac-test-relay
Scripts/package.sh
```

Copy the **TestRelay.app** printed on the last line to Applications on
both Macs. The local build is ad hoc signed.

</details>

### 2. Run locally or set up a spare Mac

Choose **Local Mac** or **Tart VM**. If the Tart template is missing, the
app offers a download of about 70 GB. You can add files and folders from
your home directory under **Local Mac** and use **Test Isolation** to
verify the disposable folders and clones. See [Disposable Locations](GUIDE.md#disposable-locations).
Tart discards the whole VM and receives no additional local folders.

Keep using your usual terminal or automation tool. Ordinary shell commands
run wherever you launch them. Only TestRelay submissions use the picker.

To run an Xcode scheme locally from a Git root, use the bundled CLI.

```sh
export PATH="/Applications/TestRelay.app/Contents/MacOS:$PATH"
# Use the environment selected in the app
testrelay test --project Demo.xcodeproj --scheme DemoMac

# Override the selection for one run
testrelay test --engine mac --project Demo.xcodeproj --scheme DemoMac
testrelay test --engine tart --project Demo.xcodeproj --scheme DemoMac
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
export PATH="/Applications/TestRelay.app/Contents/MacOS:$PATH"
testrelay hosts
testrelay pair mini
```

Paste the invitation at the prompt. You can choose any local name in place
of `mini`.

### 4. Send a test run

From the root of a Git checkout, substitute your project and shared scheme.
For iOS, choose a model available inside the Tart VM.

```sh
# macOS
testrelay test --host mini --project Demo.xcodeproj --scheme DemoMac

# iOS Simulator
testrelay test --host mini --engine tart --project Demo.xcworkspace --scheme DemoMobile --ios "iPhone 16 Pro"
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
