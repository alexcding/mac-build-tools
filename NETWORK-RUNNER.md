# Mac Build Tools network runner

Run trusted macOS or iOS Simulator tests on a spare Mac. Mac Build Tools is the
app on the host and the CLI on the client. No Tart,
VM image, SSH server, or separate account is required.

## Choose the environment

On the host, select **This Mac** and turn on **Accept work**. To use a VM, turn on **Accept work in this VM** under **Tart VM**.
Both can be on. They share pairings, so review clients before turning on **This Mac**.
Turning one off stops its running tests.

| Test sent | Where it runs |
| --- | --- |
| iOS | As macOS below. On the host itself, a simulator made for the test |
| macOS with `--environment mac` | The host's desktop |
| macOS with `--environment tart` | Tart VM |
| macOS without `--environment` | Whichever is on, or Tart VM if both are |

In Tart mode, install Tart and the Xcode template on the host. For iOS
add the iOS template. Guest jobs use a new VM with no shared host folders
and no network. Include dependencies in the snapshot or template. The VM
uses its own Xcode, simulator and build folders. The host stages the source
and results, then discards the VM. Only session and result locations apply.
A missing template or failed VM job never triggers native execution.

While a run's page is open on the client, it shows the app being tested, about one picture
a second: the simulator's screen, the VM's screen, or the windows of the Mac app the run built.
The host's desktop and other apps are never in it. Mac apps need **Allow Screen Recording**
under **This Mac** on the host, and an unlocked desktop. Pictures are not kept.

To require a particular environment, use `mbt test --host mini --environment tart`
or `--environment mac` with the project and scheme. If it is off, the command stops before
the project is uploaded. Both Macs need this version to choose when both are on. Without `--host`, the same CLI runs locally and
uses the local picker selection, initially This Mac. The original `mbt remote mini` command still works.

## Spare Mac

1. Install Xcode, open it once, complete first launch and select it for
   Command Line Tools. Use Xcode 16 or newer for the result summary. For iOS,
   prepare the Tart iOS template. Keep this Mac signed in and the
   desktop available for UI tests. Approve macOS test automation prompts
   locally on the first run.
2. Copy this build of Mac Build Tools.app to Applications and open it. Select
   **This Mac** and turn on **Accept work**, or its **Tart VM** tab to use a VM. Allow local network access and incoming
   connections when macOS asks. The Mac advertises `_macbuildtools._tcp` on
   Bonjour. The host accepts private IPv4 connections. Use the same trusted
   LAN on both Macs. The app requests that the system stay awake while sharing.
3. Choose **Settings → Invite a Mac → New invitation → Copy invitation**. Transfer it privately to
   the other Mac. Each invitation pairs one client and expires in five minutes.
   Creating one grants whoever redeems it permission to run code on this Mac.

Closing the window keeps the host active. Use the menu bar to stop sharing,
or quit the app. Sharing starts off at the next launch. Pairings are kept
until revoked. In **Settings → Manage**, use **Cancel test** to interrupt a job
or **Revoke** to stop the job and remove that client's access.

## Sending Mac

Install the same Mac Build Tools.app and Xcode Command Line Tools, including Git.
Only the host needs full Xcode. Use the executable inside the app. In Terminal
you can add it to the current shell's path with

```sh
export PATH="/Applications/Mac Build Tools.app/Contents/MacOS:$PATH"
mbt hosts
mbt pair mini
```

Paste the invitation at the hidden prompt. `mini` is a local name you choose.
If Bonjour resolution is blocked, pair with `mbt pair mini --address 192.168.1.42`,
using the spare Mac's actual LAN address. The invitation contains a pinned
certificate fingerprint, so an address change cannot authorize another host.
Use `mbt forget mini` to discard the local token. Also revoke the
old client on the host. The app stores the host identity, authorized client
token hashes and local runner credentials under
`~/Library/Application Support/MacBuildTools/Network`. Keep that folder private.

From the root of a trusted Git checkout, use a shared Xcode scheme. For example,

```sh
mbt test --host mini --project Demo.xcodeproj --scheme DemoMac
mbt test --host mini --environment tart --project Demo.xcworkspace --scheme DemoMobile --ios "iPhone 18 Pro" --os 27.3
```

Use your actual project, scheme, installed model and runtime. Omit `--os` for
the newest installed compatible iOS version. Use `--plan` to select a test
plan or `--results` to choose a parent folder for returned bundles.
The default is `~/Library/Developer/MacBuildTools/Results/run-*/Tests.xcresult`.

For CI, or an editor or agent that takes a test command, use

```sh
"/Applications/Mac Build Tools.app/Contents/MacOS/mbt" test --host mini --project Demo.xcodeproj --scheme DemoMac
```

Run from the Git root under the user that paired the runner. The command sends tracked and non-ignored new files, including local
edits. Check the snapshot for secrets. Git history, submodules, ignored
dependencies and links outside the checkout are unavailable. Logs go to
standard output when the run ends. Until then, the current step and test counts go to
standard error if both Macs have 0.3.2 or newer. A failed test exits nonzero and returns its result bundle if
available. An unavailable runner fails the command without executing it locally.

## Roles

Each paired Mac has a role on the host. Choose it on the host, in **Settings → Macs that send work here**.

| Role | See status | Run and cancel its own tests | Change options, clear kept files |
| --- | --- | --- | --- |
| Viewer | Yes | No | No |
| Tester | Yes | Yes | No |
| Admin | Yes | Yes | Yes |

A new pairing is a Tester, and so is one made before 0.3.3. The host checks the role on every
request, and a change applies at once. A Mac that becomes a Viewer has its running test stopped.
Roles, pairings and **This Mac** can be changed only on the host, so an Admin cannot promote
anyone. Changes are kept in a list with who made them, which the host and Admins can see.

A role limits what the runner accepts. It is not a sandbox. When **This Mac** is on, a Tester's code runs as
the host's user and could change its files, including these settings. Use **Tart VM** for Macs you trust less.

## Options and status

Select a paired Mac in the sidebar to see its memory, disk, load, running tests, VM images, your
recent tests, build cache and options. The host's own options are in **Settings → How their work runs**.
From Terminal:

```sh
mbt options --host mini
mbt options --host mini runs=4 jobs=4 cache=on
mbt options --host mini --json
mbt options --host mini --clear
mbt options jobs=4
```

| Option | Default | What it does |
| --- | --- | --- |
| `runs` | 1 for each 8 GB of memory, up to 4 | Runs at the same time, 1 to 8. Others queue |
| `jobs` | half the cores, 2 to 8 | Files Xcode compiles at once, up to the Mac's cores. Builds beside each other share them |
| `mirror` | on | Keep a copy of each project, so a run sends only changed files |
| `cache` | on | Keep build folders, packages and Xcode's compilation cache between runs on **This Mac** |
| `storageGB` | 20 | Limit for both. What was used longest ago is removed first |
| `wait` | on | Start a test when no other Xcode build or CI job is running, for up to 20 minutes |
| `tart` | | Turn **Tart VM** on or off. Only with `--host` |
| `display` | | `system`, `computer`, `display` or `dim`. Only with `--host` |

`wait` looks before a test starts. A build that begins later runs beside it. It knows `xcodebuild` and the job
processes of GitHub Actions, GitLab and Buildkite runners.

## Runs at the same time

Every run has its own source, build folders, home folder and simulator, so several runs of one project, or of different
worktrees, do not touch each other's files. These take turns:

- Mac UI tests and open Mac apps, which need the screen, mouse and keyboard. The host reads the scheme and test plan to
  tell, and when it can't tell, the run takes its turn.
- Runs in a Tart VM.
- Any run after the first, while too little memory is free for one more build.

UI tests are refused while an app is open there, since it could stay open for hours. Mac unit tests run beside it.
Runs still share the host's user account, so preferences (`UserDefaults`), the pasteboard and network ports are not separate.
A test that depends on those can disturb another run. Use a Tart VM for it, or set `runs=1`.

## What makes the next run faster

After a build that worked, the host keeps its build folders and packages, and gives them to the next run of that repository.
Only files that differ are replaced, so Xcode, Cargo and other tools build only what changed. Files that Git ignores,
such as a script's own build output, stay with them. The home folder is always new.

Runs at the same time each keep folders of their own. A run that has none yet starts with an APFS clone of the packages
already downloaded. The folders are dropped after two failed builds in a row, when a build is stopped half way, when Xcode
changes, and when less than 15 GB of disk is left. Use `mbt options --host mini --clear` to start afresh.

## Copies of projects

The host keeps one compressed copy for each repository and paired Mac. All worktrees of a repository share it. `mbt test`
brings it up to date on its own. To do that before a test, for example when a tool creates a worktree, run this from the Git root:

```sh
mbt mirror --host mini
```

The copy and what builds leave behind
stay in `Host/Kept.noindex`, which only the host's user can read, until they are cleared, exceed the limit or the Mac is revoked.
Turn `mirror` and `cache` off to keep nothing. Other paired Macs never use your copy or cache.

## Build locations

Open **Mac Build Tools → This Mac → Temporary test folders → Edit** on the spare Mac. Default
settings put the standard Xcode test build files inside a private job
directory. No setup is required. Pick an existing folder to move any group
to a different volume. Click **Edit** on a row or use the minus button to remove it.
Changes save immediately. **Restore** brings back default locations.
Required temporary folders remain private even when removed from the list. Stop and restart sharing for host changes to apply.
Changing a path leaves prior files and the previous folder untouched.

On the sending Mac use the same panel to set **Saved test results**. This
preference applies to the next submission. The command's `--results` option
takes priority for a single run. Each result has its own `run-*` directory.

| Location | Default and scope |
| --- | --- |
| Xcode | Current system selection. A custom Xcode.app sets DEVELOPER_DIR for this runner alone. |
| Session files | A new folder under `~/Library/Application Support/MacBuildTools/Network/Host/Sessions.noindex` with project, logs, transfers and outgoing result bundle |
| Temporary home and files | Private HOME, TMPDIR, TMP and TEMP |
| DerivedData | Per-job build database, index, SDK cache and build logs |
| Build products and intermediates | SYMROOT and OBJROOT inside DerivedData, including precompiled headers |
| Install staging | DSTROOT inside the session |
| Module and compilation caches | Private Clang and Swift module caches under DerivedData. The compilation cache is kept between runs when `cache` is on |
| Package checkouts and cache | Dedicated Swift package folders and disabled shared repository cache |
| Developer tools cache | Per-job CACHE_ROOT, CCHROOT, XDG and Cargo caches |
| Archives and exports | Temporary folders for build scripts using `$MBT_ARCHIVES` and `$MBT_EXPORTS` |
| Saved test results | A retained copy of the returned test bundle on the sender |

The test action does not create an archive or export on its own. Build
scripts must use the provided variables to opt into those two folders.
macOS test builds are signed to run locally, without a team or certificate, whatever
the project says. A capability that needs a provisioning profile may be unavailable.

Only the test result bundle and logs return to the sender. Signing keys,
provisioning profiles, installed toolchains, global preferences and
arbitrary script writes remain outside this arrangement.

To manage the same settings locally from Terminal, run

```sh
mbt locations
mbt locations --help
mbt locations --sessions "/Volumes/Build SSD/Jobs" --derived "/Volumes/Build SSD/DerivedData"
mbt locations --xcode /Applications/Xcode.app
mbt locations --derived default
mbt locations --reset
```

The last command resets every override on this Mac. The folder selection
is stored in `~/Library/Application Support/MacBuildTools/Network/locations.json`.
Client requests cannot select host folders, even from an Admin. A selected parent is never a
cleanup target. Each job creates a private subfolder in each distinct parent,
at the same path each time for one project so Xcode can reuse compiled code, with one name shared across those volumes. Cleanup checks the identity of
each recorded directory. If a drive is unavailable, reconnect it before
retrying. If a job directory was replaced, cleanup stops for inspection.

## Restarts and updates

**Accept work** stays on until someone turns it off. After the app or the Mac restarts it comes back on, with the same pairings,
address and roles, and it tries again when the network isn't up yet. For a Mac that works unattended, also turn on
**Launch Mac Build Tools at login** in Settings. After a full restart the Mac has to log in first.

The app looks for a new version every hour, installs it and restarts by itself. It waits until no run, build cache job or VM is
active and nobody is using its window, and comes back in the menu bar. Only updates signed with the release key are installed.
**Mac Build Tools → Automatically Install Updates** turns this off.

An Admin can also ask for the newest version from another Mac, with **Update Now** in the paired Mac's **Options** or:

```bash
mbt update --host mini
```

It waits for the runs there to end and says when that Mac is back.

## What gets discarded

- As many runs go at a time as `runs` says, compiling as many files as `jobs` says, with Xcode's parallel testing
  disabled. Up to 16 can be there, queued ones included. A run waits up to 3 hours for its turn, and can
  then spend 30 minutes testing.
- Every job gets its own project, temporary HOME, temporary files, DerivedData,
  Swift package checkouts, package cache, module caches and test results. What `cache` keeps moves into the next run.
  Xcode and the installed SDKs and runtime images remain in place.
- An iOS test on the host itself gets a new simulator, with no clones, and it is
  deleted when the test ends, fails or is stopped. One left by a crash is deleted
  before the next iOS test. The host's own simulators are never used or changed.
  The host needs that iOS version installed in Xcode. A host before 0.3.3 only
  runs iOS tests in Tart VM.
- A completed command cleans up before reporting. Cancellation or a lost
  connection requests cleanup. After an abrupt shutdown, starting sharing
  again retries pending cleanup. A result already returned to the sender is
  independent of the workspace.
- Limits are 512 MiB compressed source, 2 GiB expanded archive, 8 MiB logs
  and 128 MiB returned results.

When **This Mac** is on, execution is under the logged-in user. Tests and build scripts
can access the host's files, network, Keychain and desktop. App containers,
Xcode preferences, system caches, background services and changes outside
the working directory can persist. A UI test can take focus on the spare
Mac. Do not run untrusted projects or expose the port to the internet.
