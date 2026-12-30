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
    case mac, tart

    var label: String {
        switch self {
        case .mac: "Local Mac"
        case .tart: "Tart VM"
        }
    }

    static let file = RunnerLocations.file.deletingLastPathComponent().appendingPathComponent("local-engine")

    static func load(from url: URL = file) -> Self {
        guard let value = try? String(contentsOf: url, encoding: .utf8) else { return .mac }
        return value == "tart" ? .tart : .mac
    }

    func save(to url: URL = Self.file) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try rawValue.write(to: url, atomically: true, encoding: .utf8)
    }
}

struct Dashboard: View {
    @ObservedObject var runner = NetworkRunner()
    @ObservedObject var power = HostPower()
    @ObservedObject var cache = BuildCacheMonitor()
    @AppStorage("showBuildCache") private var showCache = true
    @State private var settings = false
    @State private var confirmSharing = false
    @State private var clients = false
    @StateObject private var installer = Console()
    @State private var status: TartStatus?
    @State private var problem = ""
    @State private var copying = false
    @State var destination = RelayDestination.load()

    private var tart: Bool { destination == .tart }
    private var ready: Bool { !tart || (status?.ready == true && !installer.running) }
    private var locked: Bool { runner.active || installer.running || copying }

    private func section(_ title: String, symbol: String, cache: Bool) -> some View {
        let selected = showCache == cache
        return Button { showCache = cache } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 18)
                Text(title).fontWeight(selected ? .semibold : .regular)
                Spacer()
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 12).frame(height: 35)
            .background(selected ? Color.accentColor : .clear, in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(copying || installer.running)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 32, height: 32)
                Text("Mac Build Tools").font(.headline)
            }.padding(.horizontal, 5).padding(.bottom, 19)
            section("Build Cache", symbol: "shippingbox", cache: true)
            section("Test Runner", symbol: "play.rectangle", cache: false)
            Spacer()
            if runner.active {
                Label("Sharing " + destination.label, systemImage: "network")
                    .foregroundStyle(.green).font(.callout).padding(8)
            }
            Divider()
            Button { settings.toggle() } label: {
                Label("Settings", systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Startup and display")
                .popover(isPresented: $settings, arrowEdge: .trailing) { HostSettings(power: power) }
        }.padding(12).frame(width: 192).background(.regularMaterial)
    }

    private var testRunner: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Test Runner").font(.title.bold())
            HStack {
                Picker("Run tests on", selection: Binding(get: { destination }, set: select)) {
                    ForEach(RelayDestination.allCases, id: \.self) { item in
                        Text(item.label).tag(item)
                    }
                }.pickerStyle(.segmented).frame(width: 320).disabled(locked)
                .help("Local Mac runs macOS tests. Use Tart VM for iOS tests.")
                Spacer()
                Toggle("Remote Access", isOn: Binding(get: { runner.active }, set: { enabled in
                    if enabled { confirmSharing = true } else { runner.stop() }
                }))
                .toggleStyle(.switch)
                .disabled(runner.stopping || (!runner.active && (!ready || copying)))
                .help("Let paired Macs send tests to the selected environment")
            }
            if !problem.isEmpty || !runner.problem.isEmpty {
                Text(problem.isEmpty ? runner.problem : problem).foregroundStyle(.red).textSelection(.enabled)
            }
            if runner.active {
                HStack(spacing: 8) {
                    Circle().fill(runner.address.isEmpty || runner.stopping ? Color.orange : .green).frame(width: 8, height: 8)
                    Text(runner.stopping ? "Stopping…" : runner.address.isEmpty ? "Starting…" : runner.address)
                        .textSelection(.enabled)
                    Text("Turn off Remote Access to switch.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Paired Macs…") { clients = true }.disabled(runner.address.isEmpty || runner.stopping)
                }.font(.callout)
            }
            if tart {
                TartSetup(status: $status, installer: installer, locked: locked)
            } else if power.locked == true {
                Label("Unlock this Mac to run native UI tests.", systemImage: "lock.fill").foregroundStyle(.orange)
            }
            Divider()
            if tart {
                VStack(alignment: .leading, spacing: 14) {
                    Label("Read-only template", systemImage: "lock")
                        .font(.headline)
                    Text("Mac Build Tools sends the project to a fresh VM. Xcode builds and runs the tests there. The VM is deleted after the results return.")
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
                DisposablePanel(copying: $copying, sharing: runner.active)
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            Group {
                if showCache { BuildCachePanel(cache: cache) }
                else { testRunner }
            }
            .padding(.horizontal, 24).padding(.vertical, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 836, minHeight: 590)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert(tart ? "Share disposable Tart VMs?" : "Share this Mac’s desktop?", isPresented: $confirmSharing) {
            Button("Cancel", role: .cancel) {}
            Button("Start sharing") { runner.start(environment: destination) }
        } message: {
            Text(tart ? "Paired Macs can submit tests to offline VMs here. Each VM is deleted after testing. Closing the window keeps sharing on." : "All paired Macs can run code as you, access your files and use this desktop. Only share with trusted Macs. Closing the window keeps sharing on.")
        }
        .sheet(isPresented: $clients) { RunnerPanel(runner: runner, environment: destination) }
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
    let updater = AppUpdater()
    private let runner = NetworkRunner()
    private let power = HostPower()
    private let cache = BuildCacheMonitor()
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
        if !previewOnly {
            power.start(override: displayOverride)
            updater.busy = { [weak self] in
                guard let self else { return true }
                return self.runner.clients.contains { $0.state != "Ready" } || self.cache.checking
                    || Activity.current().contains { $0.suspended != true }
            }
            updater.start()
        }
        cache.start()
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
        let view = Dashboard(runner: runner, power: power, cache: cache)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Mac Build Tools"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.setContentSize(NSSize(width: 940, height: 700))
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
    let main = menu.addItem(withTitle: "Mac Build Tools", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    if !previewOnly && !background && !checkDisplay && !isolated {
        delegate.updater.install(in: submenu)
        submenu.addItem(.separator())
    }
    submenu.addItem(withTitle: "Quit Mac Build Tools", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
