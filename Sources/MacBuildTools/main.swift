import Darwin
import Foundation

let usage = """
Mac Build Tools • Disposable workspaces for macOS

  mbt xcodebuild [--from MAIN_PROJECT] [--map-paths] XCODEBUILD_ARGS...
  mbt cache stats | clear
  mbt cache prepare [--automatic | --from MAIN_PROJECT] WORKTREE.xcworkspace|WORKTREE.xcodeproj
  mbt test [--host NAME | --local] [--environment mac|tart] --project PATH --scheme SCHEME [--plan PLAN] [--ios MODEL [--os VERSION]] [--results FOLDER]
  mbt run [--host NAME] --project PATH --scheme SCHEME [--ios MODEL [--os VERSION]] [--show]
  mbt run --environment tart [--window] [--image FOLDER] -- COMMAND [ARG ...]
  mbt run [--environment mac] [--copy-home RELATIVE_PATH ...] -- COMMAND [ARG ...]
  mbt run --workspace-only -- COMMAND [ARG ...]
  mbt locations [--check | --reset] [--sessions FOLDER] [--derived FOLDER] [--results FOLDER] ...
  mbt hosts
  mbt pair NAME [--address IP]
  mbt remote NAME --project PATH --scheme SCHEME [--plan PLAN] [--ios MODEL [--os VERSION]] [--results FOLDER]
  mbt forget NAME
  mbt mirror --host NAME
  mbt agents [--host NAME | --off]
  mbt options [--host NAME] [--json] [--clear] [NAME=VALUE ...]
  mbt demo
  mbt doctor
  mbt vm status | install-tart | install-template
  mbt vm folder [FOLDER]
  mbt vm install-runtime [--platform iOS|tvOS|watchOS|visionOS] [--from EXPORT]
  mbt vm run [--image FOLDER] [--window] [--memory-gib N] [--products BUNDLE] -- COMMAND [ARG ...]
  mbt vm agent --root PROJECT_DIRECTORY [--image FOLDER] [--window]
  mbt display --background [--virtual-display [--check | --script FILE.json]]
  mbt display (--isolated | --simulator) [--base LOCAL_VM_FOLDER]
  mbt display [--unit-test | --extended | --check | --script FILE.json [--app PATH.app]]
  mbt app [--menu-bar] [--launch-at-login | --no-launch-at-login]
                [--allow-sleep | --keep-mac-awake | --keep-awake | --dim-display]
  mbt mcp --root PROJECT_DIRECTORY

Run from the project root. Use trusted projects only.
run --project builds an app on a paired Mac, opens it there and shows it here until you stop it. Add --ios "iPhone 17" for an iPhone app.
run -- COMMAND copies the project, local tools and user apps. Direct writes are filtered.
--workspace-only skips the profile and allows external writes.
display opens the built-in desktop. --unit-test shows the bundled AppKit XCTest.
--isolated and --simulator show the local image library. Add --base to start a private copy directly.
The guest must contain Xcode and an iOS runtime to use Simulator.
--background previews the bundled AppKit form without adding a monitor.
Adding --virtual-display opens a real test window on an extra monitor and can move the Dock.
Only that mode supports background --check or --script. Both modes share your login.
--extended, --check and --script add a system-visible monitor for native apps.
"""
@MainActor
func main(_ args: [String]) throws -> Int32 {
    var options = Options(Array(args.dropFirst()))
    switch args.first {
    case "cache": return try CacheCommand().manage(Array(args.dropFirst()))
    case "xcodebuild": return try CacheCommand().build(Array(args.dropFirst()))
    case "hosts":
        try options.finish()
        try RunnerDiscovery.cli(["_hosts", RunnerDiscovery.browse()])
    case "test" where args.contains("--user") || args.contains("--result"):
        return try TestRequest(Array(args.dropFirst())).execute()
    case "test", "locations", "pair", "remote", "forget", "mirror", "options", "update", "agents", "_agent-hook":
        try RunnerDiscovery.cli(args)
    case "vm":
        try launchVMCommand(Array(args.dropFirst()))
    case "_app-picture":
        guard args.count == 3 else { throw Failure(usage) }
        AppPicture.command(folder: args[1], file: args[2])
    case "_app-live":
        AppPicture.live(Array(args.dropFirst()))
    case "_sim-live":
        SimulatorCapture.live(Array(args.dropFirst()))
    case "_display-probe":
        guard args.count == 2, let id = UInt32(args[1]) else { throw Failure(usage) }
        try runDisplayProbe(id)
        return 0
    case "display":
        if args.dropFirst().first == "--background" {
            switch try BackgroundRequest(Array(args.dropFirst(2))) {
            case .preview: launchApp(background: true)
            case .virtualDisplay: launchApp(extended: true, background: true)
            case .check: launchApp(background: true, checkDisplay: true)
            case .script(let path):
                let script = try DesktopScript(app: nil, data: Data(contentsOf: URL(fileURLWithPath: path)))
                guard !script.steps.contains(where: { $0.action == .run }) else {
                    throw Failure("Background checks accept app controls and assertions only.")
                }
                launchApp(background: true, checkDisplay: true, script: script)
            }
            return 0
        }
        if let mode = args.dropFirst().first, mode == "--isolated" || mode == "--simulator" {
            let request = try GuestRequest(Array(args.dropFirst(2)))
            launchApp(previewOnly: true, isolated: true, guestBase: request.base)
            return 0
        }
        if args == ["display", "--unit-test"] {
            launchApp(previewOnly: true, unitPreview: true)
            return 0
        }
        if let path = try options.take("--script") {
            let app = try options.take("--app").map { URL(fileURLWithPath: $0) }
            try options.finish()
            let script = try DesktopScript(app: app, data: Data(contentsOf: URL(fileURLWithPath: path)))
            launchApp(checkDisplay: true, script: script)
            return 0
        }
        if args == ["display", "--extended"] { launchApp(previewOnly: true, extended: true); return 0 }
        if args == ["display", "--check"] { launchApp(checkDisplay: true); return 0 }
        try options.finish()
        launchApp(previewOnly: true)
        return 0
    case "app":
        let flags = Array(args.dropFirst())
        let login = flags.contains("--launch-at-login")
        let disable = flags.contains("--no-launch-at-login")
        guard !(login && disable), flags.allSatisfy({
            ["--menu-bar", "--launch-at-login", "--no-launch-at-login"].contains($0)
                || DisplayPolicy(rawValue: $0) != nil
        }) else { throw Failure(usage) }
        let display = try DisplayPolicy.parse(flags)
        if login || disable { try HostPower.configureLogin(login) }
        launchApp(menuOnly: flags.contains("--menu-bar"), displayOverride: display)
        return 0
    case "demo":
        try options.finish()
        return try localRun([toolURL.path, "_offscreen"], demo: true)
    case "_offscreen":
        try options.finish()
        try offscreenDemo()
        return 0
    case "run" where !args.contains("--") && args.contains("--project"):
        try RunnerDiscovery.cli(args)
    case "run":
        guard let split = args.firstIndex(of: "--"), split + 1 < args.count else { throw Failure(usage) }
        var flags = Array(args[1..<split])
        if flags.first == "--environment" || flags.first == "--engine" {
            guard flags.count > 1 else { throw Failure(usage) }
            if flags[1] == "tart" {
                try launchVMCommand(["run"] + Array(args.dropFirst(3)))
            }
            guard flags[1] == "mac" else { throw Failure(usage) }
            flags.removeFirst(2)
        }
        let unrestricted = flags == ["--workspace-only"]
        var extra: [String] = []
        if !unrestricted {
            var profile = Options(flags)
            while let name = try profile.take("--copy-home") { extra.append(name) }
            try profile.finish()
        }
        return try localRun(Array(args.dropFirst(split + 1)), workspaceOnly: unrestricted, extra: extra)
    case "mcp":
        let root = try options.require("--root")
        try options.finish()
        try MCP.serve(directory: URL(fileURLWithPath: root))
        return 0
    case "worker":
        let previews = args.contains("--previews")
        options = Options(args.dropFirst().filter { $0 != "--previews" })
        let user = try options.require("--allow")
        try options.finish()
        // Keep the main queue available for ScreenCaptureKit callbacks.
        DispatchQueue.global(qos: .userInitiated).async {
            do { try serve(owner: user, previews: previews); exit(0) }
            catch { report(String(describing: error)); exit(1) }
        }
        dispatchMain()
    case "doctor":
        let user = try options.take("--user")
        try options.finish()
        print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · \(NSUserName())")
        print("Direct write filter: \(FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec") ? "available" : "unavailable")")
        guard let user else {
            print("Your login · Disposable project, CLI tools and user apps · Shared global apps")
            print("Offscreen input for MacBuildToolsKit views only. Native desktops share the system pointer.")
            return 0
        }
        let peer = try connectWorker(user, timeout: 4) { enabled in
            print(enabled ? "Desktop sharing enabled. Use verify --preview to test capture." : "Desktop sharing off or unsupported by this worker.")
        }
        withExtendedLifetime(peer) { print("Ready · \(user) is in the background") }
        return 0
    case "verify":
        if args.contains("--preview") {
            var flags = Options(args.dropFirst().filter { $0 != "--preview" })
            let user = try flags.require("--user")
            try flags.finish()
            try verifyPreview(user)
            return 0
        }
        return try verifyInput(Array(args.dropFirst()))
    case "desktop":
        guard let split = args.firstIndex(of: "--"), split + 1 < args.count else { throw Failure(usage) }
        options = Options(Array(args[1..<split]))
        let user = try options.require("--user")
        try options.finish()
        return try submit(Job(arguments: Array(args[(split + 1)...]), collectResults: false),
                          to: connectWorker(user), user: user, results: nil)
    case "--help", "-h", nil: print(usage); return 0
    default: report(usage); return 64
    }
}

AppSettings.move()
if Bundle.main.bundleURL.pathExtension == "app" && (CommandLine.arguments.count == 1 || CommandLine.arguments[1].hasPrefix("-psn_")) {
    launchApp()
    exit(0)
}
do { exit(try main(Array(CommandLine.arguments.dropFirst()))) }
catch { report(String(describing: error)); exit(1) }
