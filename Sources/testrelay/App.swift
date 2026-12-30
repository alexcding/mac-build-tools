import AppKit
import SwiftUI

@MainActor
final class Console: ObservableObject {
    @Published var running = false
    @Published var text = ""
    @Published var status = "Idle"
    @Published var passed: Bool?
    @Published private(set) var unitTest = false
    var pid: pid_t? { process?.processIdentifier }
    private var process: Process?
    private var stopping = false

    func start(_ args: [String], cwd: URL?) {
        guard process == nil else { return }
        let p = Process()
        p.executableURL = toolURL
        p.arguments = args
        p.currentDirectoryURL = cwd
        start(p)
    }

    func start(_ p: Process, unitTest: Bool = false) {
        guard process == nil else { return }
        self.unitTest = unitTest
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        passed = nil
        stopping = false
        text = ""
        do {
            try launchCommand(p)
        } catch {
            text = error.localizedDescription
            status = "Couldn’t start"
            passed = false
            return
        }
        running = true
        status = "Running"
        process = p
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                let message = String(decoding: data, as: UTF8.self)
                // A noisy command must not queue unbounded output on the UI thread.
                DispatchQueue.main.sync {
                    self.text += message
                    if self.text.utf8.count > 48000 { self.text = String(self.text.suffix(30000)) }
                }
            }
            p.waitUntilExit()
            let success = p.terminationReason == .exit && p.terminationStatus == 0
            DispatchQueue.main.async {
                self.running = false
                self.process = nil
                if self.stopping {
                    self.status = "Stopped"
                    self.passed = nil
                } else if unitTest {
                    // An empty XCTest selection can still return exit status zero.
                    let verified = success && Self.confirmedTest(self.text)
                    self.status = verified ? "1 test passed" : (success ? "Test unconfirmed" : "Test failed")
                    self.passed = verified
                    report("ProbeFormTests.testConfirmation · \(self.status)")
                } else {
                    self.status = success ? "Completed" : "Exit \(p.terminationStatus)"
                    self.passed = success
                }
            }
        }
    }

    static func confirmedTest(_ output: String) -> Bool {
        output.contains("ProbeFormTests testConfirmation]' passed") &&
            output.contains("Executed 1 test, with 0 failures")
    }

    func unitTestFailedToStart(_ reason: String) {
        guard process == nil else { return }
        unitTest = true
        text = reason
        status = "Couldn’t start"
        passed = false
    }

    func shutdown() {
        guard let process else { return }
        stopping = true
        terminateGroup(process)
    }

    func cancel() {
        guard let p = process else { return }
        stopping = true
        status = "Stopping"
        stop(p)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if self?.process === p && p.isRunning { stop(p, signal: SIGKILL) }
        }
    }
}

struct Dashboard: View {
    @ObservedObject var runner = NetworkRunner()
    @ObservedObject var power = HostPower()
    @State private var settings = false
    @StateObject private var console = Console()
    @StateObject private var installer = Console()
    @State private var status: TartStatus?
    @State private var receive = false
    @State private var folder: URL?
    @State private var command = "swift test"
    @State private var paths = ""
    @State private var showWindow = false
    @State private var ios = false

    private var ready: Bool { !runner.useTart || (status?.ready == true && !installer.running) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                Text("TestRelay").font(.system(size: 20, weight: .bold))
                Spacer()
                Picker("Task", selection: $receive) {
                    Label("Run locally", systemImage: "terminal").tag(false)
                    Label("Receive tests", systemImage: "antenna.radiowaves.left.and.right").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 310).controlSize(.large)
                    .disabled(console.running || runner.active)
                Button { settings.toggle() } label: {
                    Image(systemName: "gearshape").font(.title3).frame(width: 28, height: 28)
                }.buttonStyle(.plain).help("Startup and display")
                    .accessibilityLabel("Startup and display")
                    .popover(isPresented: $settings) { HostSettings(power: power) }
            }
            EnvironmentView(runner: runner, status: $status, installer: installer,
                            locked: console.running || runner.active)
            if power.locked == true && !runner.useTart {
                Label("Unlock this Mac to run native UI tests.", systemImage: "lock.fill").foregroundStyle(.orange)
            }
            Divider()
            if receive {
                RunnerPanel(runner: runner, ready: ready)
            } else {
                commandPanel
            }
        }
        .padding(.horizontal, 29).padding(.vertical, 22)
        .frame(minWidth: 760, minHeight: 570)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            console.cancel()
            installer.cancel()
        }
    }

    private var commandPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Run a command locally").font(.title2.bold())
                    Text(runner.useTart ? "Send a Git snapshot to an offline VM. The VM is deleted when the command ends." :
                        "Run in a temporary copy. Apps and tests can still access this desktop.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if console.running {
                    Button("Stop") { console.cancel() }.controlSize(.large)
                } else {
                    Button { run() } label: { Label("Run", systemImage: "play.fill").padding(.horizontal, 9) }
                        .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.return)
                        .disabled(!ready || folder == nil || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(.blue)
                    Text(folder?.path ?? (runner.useTart ? "Choose a Git project" : "Choose a project folder"))
                        .foregroundStyle(folder == nil ? .secondary : .primary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { chooseFolder() }
                }
                Divider()
                HStack {
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    TextField("Shell command", text: $command).font(.system(.body, design: .monospaced)).textFieldStyle(.plain)
                }
            }.padding(15).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.16)))
                .disabled(console.running)
            if runner.useTart {
                HStack {
                    Toggle("Show VM window", isOn: $showWindow)
                    if (status?.iosRuntimeBytes ?? 0) > 0 {
                        Toggle("Include iOS Simulator", isOn: $ios)
                    }
                }.disabled(console.running)
            } else {
                DisclosureGroup("Include extra home folders") {
                    TextField("Relative paths separated by commas", text: $paths).textFieldStyle(.roundedBorder)
                }.font(.callout).disabled(console.running)
            }
            HStack {
                Text("Output").font(.headline)
                Spacer()
                Circle().fill(console.running ? Color.orange : console.passed.map { $0 ? Color.green : .red } ?? .secondary)
                    .frame(width: 7, height: 7)
                Text(console.status).foregroundStyle(.secondary).font(.callout)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(console.text.isEmpty ? "Command output will appear here." : console.text)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(console.text.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    Color.clear.frame(height: 1).id("end")
                }.onChange(of: console.text) { proxy.scrollTo("end") }
            }.frame(minHeight: 65).background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
        }
    }

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.prompt = "Choose root"
        if picker.runModal() == .OK { folder = picker.url }
    }

    private func run() {
        if runner.useTart {
            guard ready else { return }
            var args = ["vm", "run"]
            if showWindow { args.append("--window") }
            if ios && (status?.iosRuntimeBytes ?? 0) > 0 {
                args += ["--image", URL.documentsDirectory.appendingPathComponent("TestRelay/VMs/iOS.nosync").path]
            }
            console.start(args + ["--", "/bin/sh", "-c", command], cwd: folder)
            return
        }
        let extra = paths.split(separator: ",").flatMap { ["--copy-home", $0.trimmingCharacters(in: .whitespaces)] }
        console.start(["run"] + extra + ["--", "/bin/sh", "-c", command], cwd: folder)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var window: NSWindow?
    private var menuBar: MenuBar?
    private let runner = NetworkRunner()
    private let power = HostPower()
    var displayOverride: DisplayPolicy?
    var menuOnly = false
    var previewOnly = false
    var unitPreview = false
    var isolated = false
    var guestBase: URL?
    var background = false
    var extended = false
    var checkDisplay = false
    var script: DesktopScript?
    private lazy var desktop = VirtualDesktop(guest: isolated ? IsolatedMac() : nil, background: background)
    let resolutionMenu = NSMenu(title: "Resolution")

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === resolutionMenu {
            for item in menu.items {
                item.state = desktop.resolution.rawValue == item.tag ? .on : .off
            }
        } else {
            menu.item(withTitle: "Resolution")?.isEnabled = desktop.hasCanvas && desktop.isKeyViewer
        }
    }

    @objc func chooseResolution(_ sender: NSMenuItem) {
        if let resolution = ViewerResolution(rawValue: sender.tag) {
            desktop.resolution = resolution
        }
    }

    @objc func toggleViewer() {
        if desktop.isKeyViewer { desktop.toggleFullScreen() }
        else { NSApp.keyWindow?.toggleViewerFullScreen() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if checkDisplay { desktop.check(script); return }
        if isolated {
            desktop.open()
            if let guestBase { desktop.guest?.start(base: guestBase) }
            return
        }
        if background {
            if !extended { menuBar = MenuBar(desktop: desktop) { [weak self] in self?.desktop.open() } }
            desktop.open(extended: extended)
            return
        }
        if !previewOnly { power.start(override: displayOverride) }
        menuBar = MenuBar(desktop: desktop, runner: runner) { [weak self] in self?.showDashboard() }
        if previewOnly {
            desktop.open(extended: extended, unitPreview: unitPreview)
        } else if !menuOnly { showDashboard() }
    }

    func showDashboard() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        makeDashboard().makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeDashboard() -> NSWindow {
        let view = Dashboard(runner: runner, power: power)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "TestRelay"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.setContentSize(NSSize(width: 850, height: 650))
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        return window
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if background && !extended { desktop.open(); return true }
        if !flag && !unitPreview && !isolated && !background { showDashboard() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let guest = desktop.guest, guest.busy else { return .terminateNow }
        Task {
            await guest.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        runner.stop()
        power.stop()
        desktop.end()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { unitPreview || isolated || (background && extended) }
}

@MainActor
func launchApp(menuOnly: Bool = false, displayOverride: DisplayPolicy? = nil, previewOnly: Bool = false, unitPreview: Bool = false, isolated: Bool = false, guestBase: URL? = nil, extended: Bool = false, background: Bool = false, checkDisplay: Bool = false, script: DesktopScript? = nil) {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    delegate.menuOnly = menuOnly
    delegate.displayOverride = displayOverride
    delegate.previewOnly = previewOnly
    delegate.unitPreview = unitPreview
    delegate.isolated = isolated
    delegate.guestBase = guestBase
    delegate.background = background
    delegate.extended = extended
    delegate.checkDisplay = checkDisplay
    delegate.script = script
    app.delegate = delegate
    app.setActivationPolicy(menuOnly || checkDisplay || unitPreview || isolated || background ? .accessory : .regular)
    let menu = NSMenu()
    let main = menu.addItem(withTitle: "TestRelay", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    submenu.addItem(withTitle: "Quit TestRelay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    main.submenu = submenu
    let editing = menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "")
    let edit = NSMenu(title: "Edit")
    for (name, key) in [("Cut", "x"), ("Copy", "c"), ("Paste", "v"), ("Select All", "a")] {
        edit.addItem(withTitle: name, action: NSSelectorFromString(key == "a" ? "selectAll:" : name.lowercased() + ":"), keyEquivalent: key)
    }
    editing.submenu = edit
    let view = menu.addItem(withTitle: "View", action: nil, keyEquivalent: "")
    let viewMenu = NSMenu(title: "View")
    viewMenu.delegate = delegate
    viewMenu.autoenablesItems = false
    delegate.resolutionMenu.delegate = delegate
    for resolution in ViewerResolution.allCases {
        let option = delegate.resolutionMenu.addItem(withTitle: resolution.title,
            action: #selector(AppDelegate.chooseResolution(_:)), keyEquivalent: "")
        option.tag = resolution.rawValue
        option.target = delegate
    }
    viewMenu.addItem(withTitle: "Resolution", action: nil, keyEquivalent: "").submenu = delegate.resolutionMenu
    let fullScreen = viewMenu.addItem(withTitle: "Toggle Full Screen",
        action: #selector(AppDelegate.toggleViewer), keyEquivalent: "f")
    fullScreen.target = delegate
    fullScreen.keyEquivalentModifierMask = [.control, .command]
    view.submenu = viewMenu
    app.mainMenu = menu
    withExtendedLifetime(delegate) { app.run() }
}
