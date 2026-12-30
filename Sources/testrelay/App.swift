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

enum RelayDestination: String, CaseIterable {
    case mac, tart, remote

    var label: String {
        switch self {
        case .mac: "Local Mac"
        case .tart: "Tart VM"
        case .remote: "Remote Access"
        }
    }

    static let file = RunnerLocations.file.deletingLastPathComponent().appendingPathComponent("local-engine")

    static func load(from url: URL = file) -> Self {
        guard let value = try? String(contentsOf: url, encoding: .utf8) else { return .mac }
        return value == "tart" ? .tart : .mac
    }

    func save(to url: URL = Self.file) throws {
        guard self != .remote else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try rawValue.write(to: url, atomically: true, encoding: .utf8)
    }
}

struct Dashboard: View {
    @ObservedObject var runner = NetworkRunner()
    @ObservedObject var power = HostPower()
    @State private var settings = false
    @State private var locations = false
    @StateObject private var installer = Console()
    @State private var status: TartStatus?
    @State private var problem = ""
    @State private var copying = false
    @State var destination = RelayDestination.load()

    private var tart: Bool { destination == .remote ? runner.useTart : destination == .tart }
    private var ready: Bool { !tart || (status?.ready == true && !installer.running) }
    private var locked: Bool { runner.active || installer.running || copying }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                Text("TestRelay").font(.system(size: 19, weight: .bold))
                Spacer()
                Button { settings.toggle() } label: {
                    Image(systemName: "gearshape").font(.title3).frame(width: 28, height: 28)
                }.buttonStyle(.plain).help("Startup and display")
                    .accessibilityLabel("Startup and display")
                    .popover(isPresented: $settings) { HostSettings(power: power) }
            }
            Picker("Environment", selection: Binding(get: { destination }, set: select)) {
                ForEach(RelayDestination.allCases, id: \.self) { item in
                    Text(item.label).tag(item)
                }
            }.pickerStyle(.segmented).controlSize(.large).labelsHidden()
                .frame(maxWidth: .infinity).disabled(locked)
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            if destination == .remote {
                Picker("Run incoming tests on", selection: $runner.useTart) {
                    Text("Local Mac").tag(false)
                    Text("Tart VM").tag(true)
                }.frame(maxWidth: 360).disabled(locked)
            } else {
                HStack(spacing: 14) {
                    Image(systemName: tart ? "square.3.layers.3d" : "desktopcomputer")
                        .font(.system(size: 24, weight: .medium)).foregroundStyle(tart ? Color.indigo : .blue)
                        .frame(width: 48, height: 48).background((tart ? Color.indigo : .blue).opacity(0.1), in: .rect(cornerRadius: 13))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tart ? "Disposable Mac" : Host.current().localizedName ?? "This Mac").font(.headline)
                        Text(tart ? "Each test runs in a fresh offline VM. Changes are discarded." :
                             "Tests use this desktop and its installed Xcode.").font(.callout).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if !tart {
                        Button("Edit Locations…") { locations = true }.disabled(copying)
                    }
                }
            }
            if tart {
                TartSetup(status: $status, installer: installer, locked: locked)
            } else if power.locked == true {
                Label("Unlock this Mac to run native UI tests.", systemImage: "lock.fill").foregroundStyle(.orange)
            }
            Divider()
            if destination == .remote {
                RunnerPanel(runner: runner, ready: ready)
            } else {
                if tart {
                    VStack(alignment: .leading, spacing: 14) {
                        Label("Read-only template", systemImage: "lock")
                            .font(.headline)
                        Text("TestRelay sends the project to a fresh VM. Xcode builds and runs the tests there. The VM is deleted after the results return.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if let status, status.ready {
                            LabeledContent("macOS", value: "4 CPUs · 4 GiB RAM")
                            if status.iosRuntimeBytes > 0 {
                                LabeledContent("iOS Simulator", value: "4 CPUs · 8 GiB RAM")
                            }
                        }
                        Spacer()
                    }.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    DisposablePanel(copying: $copying, editing: locations)
                }
            }
        }
        .padding(.horizontal, 25).padding(.vertical, 18)
        .frame(minWidth: 640, minHeight: 470)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $locations) { RunnerLocationsEditor() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            installer.cancel()
        }
    }

    private func select(_ choice: RelayDestination) {
        guard !locked else { return }
        do {
            try choice.save()
            destination = choice
            problem = ""
        } catch { problem = error.localizedDescription }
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
        window.setContentSize(NSSize(width: 740, height: 650))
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
