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
        case .mac: "This Mac"
        case .tart: "Tart VM"
        }
    }
    var symbol: String { self == .mac ? "desktopcomputer" : "cube" }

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
    enum Page: Hashable { case here(MacTab), mac(String, MacTab), project(String), run(String), session(UUID), settings }

    @ObservedObject var runner = NetworkRunner()
    @ObservedObject var power = HostPower()
    @ObservedObject var cache = BuildCacheMonitor()
    @ObservedObject var monitor = ActivityMonitor()
    @ObservedObject var store = RunStore()
    @ObservedObject var macs = PairedMacs()
    @ObservedObject var library = VMImages()
    @ObservedObject var mac = IsolatedMac(exclusive: true)
    @ObservedObject var projects = RemoteProjects()
    @ObservedObject var request = PageRequest()
    var openSession: (Activity) -> Void = { _ in }
    var reports: [String: HostReport] = [:]
    @State private var pairing = false
    /// The last run that took a Projects page's place. Going back to the page stays there.
    @State private var opened: String?
    @State var page: Page?
    @StateObject private var installer = Console()
    @State private var status: TartStatus?
    @State private var operation = ""
    @State private var copying = false
    @State private var window: NSWindow?
    @State private var full = false
    /// Full screen was entered for the VM, and ends with it.
    @State private var fullForVM = false

    /// The VM has the whole display.
    private var alone: Bool { full && mac.busy && current == .here(.tart) }

    static let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private var current: Page { page ?? start }
    /// The Mac that runs the projects, once there is one.
    private var start: Page { macs.macs.first.map { .mac($0.id, .projects) } ?? .here(.projects) }
    private var busy: Bool { copying || (installer.running && operation != "status") }

    /// The page something outside the window asked for.
    private func answer() {
        guard let next = request.page else { return }
        request.page = nil
        Task {
            if case .run = next { await store.load() }
            go(next)
        }
    }

    private func go(_ next: Page) { page = next }

    // MARK: Sidebar

    private func item(_ title: String, detail: String = "", ready: Bool = false, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(selected ? Color.accentColor : .secondary)
                Text(title).fontWeight(selected ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if ready { Dot(color: .ready) }
                if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(selected ? Color.primary.opacity(0.09) : .clear, in: .rect(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).accessibilityValue(ready ? "Ready" : detail)
    }

    /// The Mac a page belongs to. Nil is this one.
    private var shown: String? {
        switch current {
        case .mac(let name, _): name
        case .run(let id): store.runs.first { $0.id == id }?.host
        default: nil
        }
    }

    private var sidebar: some View {
        let running = store.running
        return VStack(alignment: .leading, spacing: 2) {
            Text("Macs").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 10).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
            item("This Mac", detail: mac.busy ? "VM open" : "", ready: runner.active && !mac.busy, symbol: "laptopcomputer",
                 selected: current != .settings && shown == nil) { go(.here(.projects)) }.disabled(busy)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(macs.macs) { mac in
                        let status = macs.status(mac, running: running)
                        item(mac.id, detail: status == "Ready" ? "" : status, ready: status == "Ready", symbol: "macmini", selected: shown == mac.id) { go(.mac(mac.id, .projects)) }
                    }
                    item("Add Mac", symbol: "plus", selected: false) { pairing = true }
                }
            }.scrollBounceBehavior(.basedOnSize)
            Spacer(minLength: 0)
            item("Settings", symbol: "gearshape", selected: current == .settings) { go(.settings) }.disabled(busy)
        }
        // Clear of the window's own buttons, which stand over the sidebar.
        .padding(.top, 50).padding([.horizontal, .bottom], 10).frame(width: 224)
        .background(SidebarMaterial())
    }

    // MARK: Pages

    @ViewBuilder private var content: some View {
        let sessions = monitor.jobs
        switch current {
        case .here(let tab): here(tab)
        case .project(let path) where cache.projects.contains(path):
            ProjectBranches(path: path, cache: cache) { go(.here(.cache)) }
        case .project:
            here(.cache)
        case .run(let id) where store.runs.contains { $0.id == id }:
            if let run = store.runs.first(where: { $0.id == id }), run.isApp {
                AppPage(run: run, store: store, runner: runner) { go(run.host.map { .mac($0, .projects) } ?? .here(.projects)) }.id(id)
            } else if let run = store.runs.first(where: { $0.id == id }) { RunPage(run: run, store: store, runner: runner) { go(run.host.map { .mac($0, .projects) } ?? .here(run.environment == .tart ? .tart : .projects)) }.id(id) }
        case .session(let id) where sessions.contains { $0.id == id }:
            if let job = sessions.first(where: { $0.id == id }) {
                SessionPage(job: job, monitor: monitor) { openSession(job) }.id(id)
            }
        case .mac(let name, let tab) where macs.macs.contains { $0.id == name }:
            MacPage(name: name, tab: tab, choose: { go(.mac(name, $0)) }, macs: macs, store: store, runner: runner, projects: projects,
                    open: { go(.run($0.id)) }, report: reports[name]).id(name)
        case .settings:
            HostSettings(runner: runner, power: power, macs: macs, store: store)
        case .run, .session, .mac: here(.projects)
        }
    }

    /// This Mac, laid out as a paired one is.
    private func here(_ tab: MacTab) -> some View {
        VStack(spacing: 0) {
            if !alone {
                PageHeader(title: "This Mac", detail: accepting) {
                    Text("Accept work").foregroundStyle(.secondary).accessibilityHidden(true)
                    Toggle("Accept work", isOn: Binding(get: { !runner.wanted.isEmpty }, set: { if $0 { runner.accept(.mac) } else { runner.turnOff() } }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.regular).disabled(runner.stopping || copying)
                        .help("Let your other Macs run their projects here. Pair them in Settings.")
                }
                Divider()
                MacTabs(selected: tab) { go(.here($0)) }.disabled(busy)
            }
            if tab == .cache {
                BuildCachePanel(cache: cache) { go(.project($0)) }
            } else {
                TestRunnerPanel(environment: tab == .tart ? .tart : .mac, runner: runner, power: power, store: store, installer: installer, library: library, mac: mac,
                                projects: projects, status: $status, operation: $operation, copying: $copying,
                                alone: alone, fullScreen: { fullForVM = !full; window?.toggleFullScreen(nil) }, invite: { go(.settings) }) { go(.run($0.id)) }
                    .id(tab)
            }
        }
    }

    private var accepting: String {
        if runner.stopping { return "Turning off…" }
        if runner.wanted.isEmpty { return "Only your own work runs here" }
        if runner.address.isEmpty { return "Turning on…" }
        let working = runner.clients.filter { $0.state != "Ready" }
        return working.isEmpty ? "Other Macs can run their projects here, at \(runner.address)" : "Working for " + working.map(\.name).joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 0) {
            if !alone {
                sidebar
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(alone ? .black : Color.page)
        }
        // In full screen the top inset is the camera housing. Keep the VM clear of it.
        .ignoresSafeArea(edges: alone ? [] : .top)
        .frame(minWidth: 850, minHeight: 590)
        .background(WindowReader { window = $0 })
        .sheet(isPresented: $pairing) { PairSheet(macs: macs) }
        .onAppear { store.refresh(); macs.refresh(); answer() }
        .onChange(of: request.page) { answer() }
        .onChange(of: store.runs) {
            projects.seed(store.runs)
            // What was started on a Projects page takes its place.
            if case .mac(_, .projects) = current, let run = store.running.first(where: { projects.starting.values.contains($0.pid) }), run.id != opened {
                opened = run.id
                go(.run(run.id))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { if $0.object as? NSWindow === window { full = true } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) {
            if $0.object as? NSWindow === window { full = false; fullForVM = false }
        }
        .onChange(of: mac.busy) { if !mac.busy && full && fullForVM { window?.toggleFullScreen(nil) } }
        .onReceive(Self.tick) { _ in
            // Nothing is read for a window that is closed, minimized or covered.
            guard let window, window.occlusionState.contains(.visible) else { return }
            store.refresh()
            macs.refresh()
        }
        .onAppear { request.busy = { busy } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in installer.cancel() }
    }
}

/// A page asked for from outside the window, as `mbt run --show` does.
@MainActor
final class PageRequest: ObservableObject {
    /// Whether the window is setting up an image or checking folders, which a restart would cut short.
    var busy: () -> Bool = { false }
    @Published var page: Dashboard.Page?
}

private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    final class Reader: NSView {
        var found: (NSWindow?) -> Void = { _ in }
        override func viewDidMoveToWindow() { let window = window; DispatchQueue.main.async { self.found(window) } }
    }
    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.found = found
        return view
    }
    func updateNSView(_ view: Reader, context: Context) {}
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var window: NSWindow?
    private var menuBar: MenuBar?
    let updater = AppUpdater()
    private let runner = NetworkRunner(defaults: .standard)
    private let power = HostPower()
    private let cache = BuildCacheMonitor()
    private let mac = IsolatedMac(exclusive: true)
    private let projects = RemoteProjects()
    private let request = PageRequest()
    private let store = RunStore()
    private let macs = PairedMacs()
    private var termination: DispatchSourceSignal?
    var displayOverride: DisplayPolicy?
    var menuOnly = false
    var updated = false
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
            runner.about = { [power, updater] in
                ["version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                 "display": power.policy.key, "login": power.login == .enabled ? "on" : "off", "updates": updater.state]
            }
            runner.update = { [updater] in updater.install() }
            updater.changed = { [runner] in runner.describe() }
            runner.setDisplay = { [power] in if power.policy != $0 { power.set($0) } }
            power.changed = { [runner] in runner.describe() }
            updater.busy = { [weak self] in
                guard let self else { return true }
                return self.runner.clients.contains { $0.state != "Ready" } || self.cache.checking || self.mac.busy || self.request.busy()
                    || Activity.current().contains { $0.suspended != true } || TestRun.load().contains(where: \.alive)
            }
            updater.start()
            runner.resume()
            // The hook in the agents' settings is this version's too.
            if updated, let host = macs.agents { macs.sendAgents(host) }
        }
        cache.start()
        // A new worktree gets the project's Xcode scheme soon after it is made.
        Task { [projects] in
            while true { projects.refresh(); try? await Task.sleep(for: .seconds(20)) }
        }
        // Quit in full, so an open VM's copy is deleted. A handler, unlike SIG_IGN, is not passed on to helpers.
        signal(SIGTERM, { _ in })
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        // Quitting waits for the VM. From a main queue block it would hold up the tasks that stop it.
        source.setEventHandler { RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } } }
        source.resume()
        termination = source
        menuBar = MenuBar(desktop: desktop, runner: runner, sent: .init(macs: macs, store: store, cache: cache), show: { [weak self] page in
            self?.request.page = page
            self?.showDashboard()
        }) { [weak self] in self?.showDashboard() }
        if previewOnly {
            desktop.open(extended: extended, unitPreview: unitPreview)
        } else if !menuOnly { showDashboard() }
    }

    /// mac-build-tools://run/ID opens that run's page. It starts nothing.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.scheme == "mac-build-tools" && $0.host() == "run" }),
              let id = UUID(uuidString: url.lastPathComponent) else { return }
        request.page = .run(id.uuidString)
        showDashboard()
    }

    func showDashboard() {
        (window ?? makeDashboard()).showSession()
    }

    private func makeDashboard() -> NSWindow {
        let view = Dashboard(runner: runner, power: power, cache: cache, monitor: menuBar?.monitor ?? ActivityMonitor(), store: store, macs: macs, mac: mac,
                             projects: projects, request: request,
                             openSession: { [weak self] in self?.menuBar?.windows.show($0) })
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Mac Build Tools"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.setContentSize(NSSize(width: 1120, height: 740))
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
        guard let guest = desktop.guest ?? (mac.busy ? mac : nil), guest.busy else { return .terminateNow }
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
    AppSettings.move()
    let app = NSApplication.shared
    let delegate = AppDelegate()
    // After it updated itself it comes back in the menu bar, and takes nobody's screen.
    delegate.updated = AppUpdater.cameBack()
    let menuOnly = delegate.updated || menuOnly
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
