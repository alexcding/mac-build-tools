# TestRelay

Run Xcode tests on a spare Mac while you keep working. The spare Mac handles
the build, Simulator windows and UI automation. Your terminal gets the test
status and an `.xcresult` bundle you can open in Xcode.

TestRelay is a standalone macOS app and CLI. The network runner uses the
Xcode installation on the spare Mac. It needs no VM image or CI service.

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

### 2. Set up the spare Mac

Open Xcode once and install any iOS Simulator runtimes you need. Keep the
Mac signed in and unlocked for UI tests. In TestRelay, choose **Test runner
→ Start sharing**, then **New invitation → Copy invitation**. Transfer the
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
For iOS, choose a device model available on the spare Mac.

```sh
# macOS
testrelay remote mini --project Demo.xcodeproj --scheme DemoMac

# iOS Simulator
testrelay remote mini --project Demo.xcworkspace --scheme DemoMobile --ios "iPhone 16 Pro"
```

The snapshot includes tracked edits and unignored new files. Check for
secrets before sending it. Results go to
`~/Library/Developer/TestRelay/Results/` on the sending Mac.

## What gets cleaned up

Each host runs one job at a time. Other clients queue. Every job gets a
temporary project copy, home directory, DerivedData and package caches.
For iOS, TestRelay creates a fresh simulated device for the job and removes
it afterward. You can change the host's build locations before sharing.

**Only pair trusted clients and run trusted projects.** A paired client can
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
