# TestRelay network runner

Run trusted macOS or iOS Simulator tests on a spare Mac. TestRelay is the
app on the host and the CLI on the client. No Cascade installation, Tart,
VM image, SSH server, or separate account is required.

## Choose the environment

Select **Remote Access** on the host and choose **Local Mac** or **Tart VM**.
Stop sharing before switching. Existing pairings carry over, so review clients
before allowing native access. Only the host chooses the environment.

In Tart mode, install Tart and the Xcode template on the host. For iOS
add the iOS template. Guest jobs use a new VM with no shared host folders
and no network. Include dependencies in the snapshot or template. The VM
uses its own Xcode, simulator and build folders. The host stages the source
and results, then discards the VM. Only session and result locations apply.
A missing template or failed VM job never triggers native execution.

To require a particular environment, use `testrelay test --host mini --engine tart`
or `--engine mac` with the project and scheme. A mismatch stops before
the project is uploaded. Without `--host`, the same CLI runs locally and
uses the local picker selection, initially Local Mac. The original `testrelay remote mini` command still works.

## Spare Mac

1. Install Xcode, open it once, complete first launch and select it for
   Command Line Tools. Use Xcode 16 or newer for the result summary. Install
   the iOS runtime you need once in Xcode. Keep this Mac signed in and the
   desktop available for UI tests. Approve macOS test automation prompts
   locally on the first run.
2. Copy this build of TestRelay.app to Applications and open it. Select
   **Remote Access → Start sharing**. Allow local network access and incoming
   connections when macOS asks. The Mac advertises `_testrelay._tcp` on
   Bonjour. The host accepts private IPv4 connections. Use the same trusted
   LAN on both Macs. The app requests that the system stay awake while sharing.
3. Choose **New invitation → Copy invitation**. Transfer it privately to
   the other Mac. Each invitation pairs one client and expires in five minutes.
   Creating one grants whoever redeems it permission to run code on this Mac.

Closing the window keeps the host active. Use the menu bar to stop sharing,
or quit the app. Sharing starts off at the next launch. Pairings are kept
until revoked. In **Remote Access**, use **Cancel test** to interrupt a job
or **Revoke** to stop the job and remove that client's access.

## Sending Mac

Install the same TestRelay.app and Xcode Command Line Tools, including Git.
Only the host needs full Xcode. Use the executable inside the app. In Terminal
you can add it to the current shell's path with

```sh
export PATH="/Applications/TestRelay.app/Contents/MacOS:$PATH"
testrelay hosts
testrelay pair mini
```

Paste the invitation at the hidden prompt. `mini` is a local name you choose.
If Bonjour resolution is blocked, pair with `testrelay pair mini --address 192.168.1.42`,
using the spare Mac's actual LAN address. The invitation contains a pinned
certificate fingerprint, so an address change cannot authorize another host.
Use `testrelay forget mini` to discard the local token. Also revoke the
old client on the host. The app stores the host identity, authorized client
token hashes and local runner credentials under
`~/Library/Application Support/TestRelay/Network`. Keep that folder private.

From the root of a trusted Git checkout, use a shared Xcode scheme. For example,

```sh
testrelay test --host mini --project Demo.xcodeproj --scheme DemoMac
testrelay test --host mini --project Demo.xcworkspace --scheme DemoMobile --ios "iPhone 18 Pro" --os 27.3
```

Use your actual project, scheme, installed model and runtime. Omit `--os` for
the newest installed compatible iOS version. Use `--plan` to select a test
plan or `--results` to choose a parent folder for returned bundles.
The default is `~/Library/Developer/TestRelay/Results/run-*/Tests.xcresult`.

For Cascade or another CI client, set the ordinary test command to

```sh
/Applications/TestRelay.app/Contents/MacOS/testrelay test --host mini --project Demo.xcodeproj --scheme DemoMac
```

Run from the Git root under the user that paired the runner. The command sends tracked and non-ignored new files, including local
edits. Check the snapshot for secrets. Git history, submodules, ignored
dependencies and links outside the checkout are unavailable. Logs go to
standard output. A failed test exits nonzero and returns its result bundle if
available. An unavailable runner fails the command without executing it locally.

## Build locations

Open **TestRelay → Local Mac → Locations** on the spare Mac. Default
settings put the standard Xcode test build files inside a private job
directory. No setup is required. Pick an existing folder to move any group
to a different volume. Use the reset arrow for one row or **Restore defaults**
for all rows, then **Save**. Stop and restart sharing for host changes to apply.
Changing a path leaves prior files and the previous folder untouched.

On the sending Mac use the same panel to set **Saved test results**. This
preference applies to the next submission. The command's `--results` option
takes priority for a single run. Each result has its own `run-*` directory.

| Location | Default and scope |
| --- | --- |
| Xcode | Current system selection. A custom Xcode.app sets DEVELOPER_DIR for this runner alone. |
| Session files | A new folder under `~/Library/Application Support/TestRelay/Network/Host/Sessions.noindex` with project, logs, transfers and outgoing result bundle |
| Temporary home and files | Private HOME, TMPDIR, TMP and TEMP |
| DerivedData | Per-job build database, index, SDK cache and build logs |
| Build products and intermediates | SYMROOT and OBJROOT inside DerivedData, including precompiled headers |
| Install staging | DSTROOT inside the session |
| Module and compilation caches | Private Clang, Swift and compilation caches under DerivedData |
| Package checkouts and cache | Dedicated Swift package folders and disabled shared repository cache |
| Developer tools cache | Per-job CACHE_ROOT, CCHROOT, XDG and Cargo caches |
| Archives and exports | Temporary folders for build scripts using `$TESTRELAY_ARCHIVES` and `$TESTRELAY_EXPORTS` |
| Saved test results | A retained copy of the returned test bundle on the sender |

The test action does not create an archive or export on its own. Build
scripts must use the provided variables to opt into those two folders.
Only the test result bundle and logs return to the sender. Signing keys,
provisioning profiles, installed toolchains, global preferences and
arbitrary script writes remain outside this arrangement.

To manage the same settings locally from Terminal, run

```sh
testrelay locations
testrelay locations --help
testrelay locations --sessions "/Volumes/Build SSD/Jobs" --derived "/Volumes/Build SSD/DerivedData"
testrelay locations --xcode /Applications/Xcode.app
testrelay locations --derived default
testrelay locations --reset
```

The last command resets every override on this Mac. The folder selection
is stored in `~/Library/Application Support/TestRelay/Network/locations.json`.
Client requests cannot select host folders. A selected parent is never a
cleanup target. Each job creates a private subfolder in each distinct parent,
with one name shared across those volumes. Cleanup checks the identity of
each recorded directory. If a drive is unavailable, reconnect it before
retrying. If a job directory was replaced, cleanup stops for inspection.

## What gets discarded

- Only one test runs at a time, with two Xcode build jobs and parallel testing
  disabled. Up to four clients can have one request each, including queued
  requests. A run can spend 30 minutes testing within a 40-minute queue and
  execution window.
- Every job gets its own project, temporary HOME, temporary files, DerivedData,
  Swift package checkouts, package cache, module caches and test results.
  Xcode and the installed SDKs and runtime images remain in place.
- For iOS the runner creates a fresh device and passes its exact ID to Xcode.
  There is no fallback to an existing device. Cleanup verifies its random name
  and ID before removing it. A failed cleanup blocks subsequent tests until
  the pending device can be accounted for. Check the host if a device was
  renamed. Never erase all simulators to clear a pending job.
- A completed command cleans up before reporting. Cancellation or a lost
  connection requests cleanup. After an abrupt shutdown, starting sharing
  again retries pending cleanup. A result already returned to the sender is
  independent of the workspace.
- Limits are 512 MiB compressed source, 2 GiB expanded archive, 8 MiB logs
  and 128 MiB returned results.

In Local Mac mode, execution is under the logged-in user. Tests and build scripts
can access the host's files, network, Keychain and desktop. App containers,
Xcode preferences, system caches, background services and changes outside
the working directory can persist. A UI test can take focus on the spare
Mac. Do not run untrusted projects or expose the port to the internet.
