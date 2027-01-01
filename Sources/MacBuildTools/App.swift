import AppKit
import Combine
import SwiftUI
import Virtualization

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
    /// cache and tart name a paired Mac, or none for this one. branches is one project in this Mac's build cache.
    enum Page: Hashable { case home, project(String), cache(String?), branches(String), tart(String?), run(String), session(UUID), settings }

    @ObservedObject var runner = NetworkRunner()
    @ObservedObject var power = HostPower()
    @ObservedObject var cache = BuildCacheMonitor()
    @ObservedObject var monitor = ActivityMonitor()
    @ObservedObject var store = RunStore()
    @ObservedObject var macs = PairedMacs()
    @ObservedObject var library = VMImages()
    @ObservedObject var mac = IsolatedMac(exclusive: true)
    @ObservedObject var request = PageRequest()
    @ObservedObject var focus = AppFocus()
    var openSession: (Activity) -> Void = { _ in }
    var reports: [String: HostReport] = [:]
    @State private var pairing = false
    @State private var hook: HookChanges?
    @State var page: Page?
    @StateObject private var installer = Console()
    @State private var status: TartStatus?
    @State private var operation = ""
    @State private var copying = false
    @State private var window: NSWindow?
    @State private var full = false
    @AppStorage("sidebarHidden") private var hidden = false
    /// Only beside a project or a run. Any other page is a step on the way to one.
    private var slim: Bool {
        switch current {
        case .project, .run: hidden
        default: false
        }
    }
    /// Full screen was entered for what the page shows, and ends with it.
    @State private var fullForPage = false

    /// The VM has the whole display.
    private var alone: Bool { full && filling }
    private var filling: Bool {
        switch current {
        case .tart(nil): mac.busy
        default: false
        }
    }
    private var sent: [SentProject] { SentProject.list(macs, store) }

    static let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private var current: Page {
        // One that was removed gives way to the next.
        if case .project(let id) = page, macs.work.projects[id] == nil { return start }
        return page ?? start
    }
    /// What is running, else what ran last, else how to begin.
    private var start: Page {
        let sent = sent
        let last = sent.first(where: \.live) ?? sent.max { ($0.run?.started ?? .distantPast) < ($1.run?.started ?? .distantPast) }
        return last.map { .project($0.id) } ?? .home
    }
    private var busy: Bool { copying || (installer.running && operation != "status") }

    /// The page something outside the window asked for.
    private func answer() {
        guard let next = request.page else { return }
        request.page = nil
        Task {
            if case .run(let id) = next {
                await store.load()
                macs.reload()
                // A run of a listed project is on that project's page.
                if let project = store.runs.first(where: { $0.id == id })?.repository, macs.work.projects[project] != nil { go(.project(project)); return }
            }
            go(next)
        }
    }

    private func go(_ next: Page) { page = next }

    // MARK: Sidebar

    private func item(_ title: String, detail: String = "", ready: Bool = false, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(selected ? .white : .secondary)
                Text(title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if ready { Dot(color: .ready) }
                if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.75)) : AnyShapeStyle(.secondary)).lineLimit(1) }
            }.foregroundStyle(selected ? .white : .primary)
            .padding(.horizontal, 10).frame(height: 32)
            .background(selected ? Color.accentColor : .clear, in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).accessibilityValue(ready ? "Ready" : detail)
    }

    /// A project, or a run another Mac sent here, on two lines.
    private func entry(_ name: String, _ line: String, run: TestRun?, live: Bool, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: run?.symbol(alive: live) ?? "folder").font(.system(size: 14)).foregroundStyle(run?.color(alive: live) ?? .secondary)
                    .frame(width: 32, height: 32).background(selected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.primary.opacity(0.06)), in: .circle)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).fontWeight(.semibold).truncationMode(.middle)
                    Text(line).font(.system(size: 11)).foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary)).truncationMode(.tail)
                }.foregroundStyle(selected ? .white : .primary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 7).frame(height: 46)
            .background(selected ? Color.accentColor : .clear, in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine).accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.leading, 10).padding(.top, 16).padding(.bottom, 4).accessibilityAddTraits(.isHeader)
    }

    /// This Mac only works for others.
    private var serving: Bool { macs.macs.isEmpty && (!runner.clients.isEmpty || runner.active) }

    @ViewBuilder private var top: some View {
        if serving {
            HStack(spacing: 9) {
                Image(systemName: "macmini").foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Accepting work").fontWeight(.semibold)
                    Text(runner.clients.isEmpty ? "Waiting for the first Mac" : "From " + runner.clients.map(\.name).formatted()).font(.system(size: 11)).foregroundStyle(.secondary)
                }.lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Dot(color: runner.address.isEmpty ? .secondary : .ready)
            }.padding(.horizontal, 10).padding(.vertical, 8).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.06))).accessibilityElement(children: .combine)
        } else if macs.macs.isEmpty {
            item("Add a Mac…", symbol: "plus", selected: false) { pairing = true }
        } else {
            UseRow(macs: macs, add: { pairing = true }, hook: showHook)
        }
    }

    private func showHook() {
        let name = macs.used?.id
        Task { hook = await Task.detached { HookChanges(text: (try? RunnerDiscovery.output(["agents", "--show"] + (name.map { ["--host", $0] } ?? [])))
            .map { String(decoding: $0, as: UTF8.self) } ?? "Couldn’t read the changes.") }.value }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            top
            if serving {
                heading("Work from other Macs")
                let runs = store.runs.filter { $0.sender != nil }.prefix(8)
                if runs.isEmpty { empty("None yet. It appears here by itself.") }
                list { ForEach(runs) { received($0) } }
            } else {
                let sent = sent
                heading("Projects")
                if sent.isEmpty { empty("None yet. They appear here by themselves.") }
                // An app's line says how long it is open.
                TimelineView(.periodic(from: .now, by: 30)) { time in
                    list { ForEach(sent) { project in
                        entry(project.name, project.line(time.date), run: project.run, live: project.live, selected: current == .project(project.id)) { go(.project(project.id)) }.help(project.path)
                    } }
                }
                // A Mac that also works for others says so while it does.
                let runs = store.running.filter { $0.sender != nil }
                if !runs.isEmpty {
                    heading("Work from other Macs")
                    ForEach(runs) { received($0) }
                }
            }
            Spacer(minLength: 0)
            let bytes = cache.usage.bytes
            item("Build Cache", detail: bytes > 0 ? short(bytes) : "", symbol: "internaldrive", selected: caching) { go(.cache(nil)) }.disabled(busy)
            item("Tart VM", detail: mac.busy ? "On" : "Off", symbol: "display", selected: virtual) { go(.tart(nil)) }.disabled(busy)
            item("Settings", symbol: "gearshape", selected: current == .settings) { go(.settings) }.disabled(busy)
        }
        // Clear of the window's own buttons, which stand over the sidebar.
        .padding(.top, 62).padding([.horizontal, .bottom], 10).frame(width: 256)
        .overlay(alignment: .topTrailing) {
            switch current {
            case .project, .run:
                ToolGroup { Button { hidden = true } label: { ToolSymbol(name: "sidebar.left") } }.help("Hide Sidebar").accessibilityLabel("Hide Sidebar").padding(.top, 10).padding(.trailing, 10)
            default: EmptyView()
            }
        }
        .background(SidebarMaterial())
    }

    private func received(_ run: TestRun) -> some View {
        let live = store.live.contains(run.id)
        return entry(run.scheme, "\(run.origin), \(run.summary(alive: live).lowercased())", run: run, live: live, selected: current == .run(run.id)) { go(.run(run.id)) }
    }

    private var caching: Bool { switch current { case .cache, .branches: true; default: false } }
    private var virtual: Bool { if case .tart = current { true } else { false } }

    private func empty(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10)
    }

    private func list(@ViewBuilder _ rows: () -> some View) -> some View {
        ScrollView { VStack(alignment: .leading, spacing: 2) { rows() } }.scrollBounceBehavior(.basedOnSize)
    }

    // MARK: Pages

    @ViewBuilder private var content: some View {
        let sessions = monitor.jobs
        switch current {
        case .project(let id):
            if let project = sent.first(where: { $0.id == id }) {
                ProjectPage(project: project, macs: macs, store: store, runner: runner, focus: focus, report: macs.used.flatMap { reports[$0.id] }).id(id)
            }
        case .cache(let name):
            VStack(spacing: 0) {
                header("Build Cache", name == nil ? "What Xcode doesn’t have to fetch or build again" : "What is kept there between runs", name) { go(.cache($0)) }
                if let name { RemotePanel(name: name, part: .cache, report: reports[name]).id(name) } else { BuildCachePanel(cache: cache) { go(.branches($0)) } }
            }
        case .branches(let path) where cache.projects.contains(path):
            ProjectBranches(path: path, cache: cache) { go(.cache(nil)) }
        case .tart(let name):
            VStack(spacing: 0) {
                if !alone { header("Tart VM", mac.busy && name == nil ? "Open, and deleted when you stop it" : "A clean Mac for each test, deleted after it", name) { go(.tart($0)) } }
                if let name { RemotePanel(name: name, part: .tart, report: reports[name]).id(name) } else {
                    TartPanel(runner: runner, store: store, installer: installer, library: library, mac: mac,
                              status: $status, operation: $operation, copying: $copying, alone: alone, fullScreen: toggleFull) { go(.run($0.id)) }
                }
            }
        case .run(let id) where store.runs.contains { $0.id == id }:
            if let run = store.runs.first(where: { $0.id == id }) {
                RunPage(run: run, store: store, runner: runner, back: serving ? nil : { go(run.host == nil && run.environment == .tart ? .tart(nil) : start) }, focus: focus).id(id)
            }
        case .session(let id) where sessions.contains { $0.id == id }:
            if let job = sessions.first(where: { $0.id == id }) {
                SessionPage(job: job, monitor: monitor) { openSession(job) }.id(id)
            }
        case .settings:
            HostSettings(runner: runner, power: power, macs: macs, store: store, copying: $copying)
        case .home, .branches, .run, .session:
            HomePage(macs: macs, runner: runner, add: { pairing = true }) { go(.settings) }
        }
    }

    /// Both Macs have a cache and may have a VM. This one's comes first.
    private func header(_ title: String, _ detail: String, _ name: String?, choose: @escaping (String?) -> Void) -> some View {
        VStack(spacing: 0) {
            PageHeader(title: title, detail: detail) {
                if !macs.macs.isEmpty {
                    Picker("Mac", selection: Binding(get: { name }, set: { choose($0) })) {
                        Text("On this Mac").tag(String?.none)
                        ForEach(macs.macs) { Text("On \($0.id)").tag(Optional($0.id)) }
                    }.labelsHidden().fixedSize().disabled(busy || mac.busy)
                }
            }
        }
    }

    /// An empty toolbar, which puts the window's buttons in the middle of the pages' own bars.
    private func bar(_ window: NSWindow?) {
        guard let window, !window.styleMask.contains(.fullScreen), window.toolbar == nil else { return }
        window.toolbarStyle = .unified
        window.toolbar = NSToolbar()
    }

    private func toggleFull() { fullForPage = !full; window?.toggleFullScreen(nil) }

    var body: some View {
        HStack(spacing: 0) {
            if !alone && !focus.alone && !slim {
                sidebar
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(alone ? .black : Color.page)
        }
        // In full screen the top inset is the camera housing. Keep the VM clear of it.
        .ignoresSafeArea(edges: alone ? [] : .top)
        .frame(minWidth: focus.alone ? AppBar.least.width : 850, minHeight: focus.alone ? AppBar.least.height : 590)
        // After the window hears of its new smallest size.
        .onChange(of: focus.alone) { DispatchQueue.main.async { focus.place() } }
        .onChange(of: focus.app) { focus.follow() }
        .onChange(of: focus.size) { old, new in
            // The first picture, or a phone turned on its side.
            if focus.alone, let new, focus.app == nil, old.map({ ($0.width > $0.height) != (new.width > new.height) }) ?? true { DispatchQueue.main.async { focus.place() } }
        }
        .environment(\.showSidebar, slim ? { hidden = false } : nil)
        .background(WindowReader {
            window = $0
            if let window = $0 { focus.window = window }
            bar($0)
        })
        .sheet(isPresented: $pairing) { PairSheet(macs: macs) }
        .sheet(item: $hook) { HookSheet(changes: $0) }
        .onAppear { store.refresh(); macs.refresh(); cache.refresh(); answer() }
        .onChange(of: request.page) { answer() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { if $0.object as? NSWindow === window { full = true; window?.toolbar = nil } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) {
            if $0.object as? NSWindow === window { full = false; fullForPage = false; bar(window) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { if $0.object as? NSWindow === window { focus.resized(ended: false) } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { if $0.object as? NSWindow === window { focus.resized(ended: true) } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { if $0.object as? NSWindow === window { focus.close() } }
        .onChange(of: filling) { if !filling && full && fullForPage { window?.toggleFullScreen(nil) } }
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
    private let request = PageRequest()
    private let focus = AppFocus()
    private let store = RunStore()
    private let macs = PairedMacs()
    private var termination: DispatchSourceSignal?
    private var closing: NSObjectProtocol?
    private var asked = false
    private let access = HostAccessAsker()
    private var serving: AnyCancellable?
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

    @objc func closeWindow() {
        // Pressed in a VM's screen, it is the VM's.
        if let screen = NSApp.keyWindow?.firstResponder as? VZVirtualMachineView, let event = NSApp.currentEvent, event.type == .keyDown { screen.keyDown(with: event) }
        else { NSApp.keyWindow?.performClose(nil) }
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
            serving = runner.$clients.map { !$0.isEmpty }.removeDuplicates().filter { $0 }.sink { [access] _ in access.paired() }
            runner.resume()
            // The hook in the agents' settings is this version's too.
            if updated, macs.on, let host = macs.used { macs.use(host.id) }
        }
        cache.start()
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
        }, app: { [weak self] in self?.showApp($0, page: $1) }) { [weak self] in self?.showDashboard() }
        if previewOnly {
            desktop.open(extended: extended, unitPreview: unitPreview)
        } else {
            // Its Dock icon is there with a window, and goes with the last one.
            closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { Self.leaveDock() } }
            }
            if asked || (!menuOnly && !Self.startedAtLogin) { showDashboard() }
        }
    }

    private static var startedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    static func leaveDock() {
        // A hidden app's windows say they are not visible.
        guard NSApp.activationPolicy() == .regular, !NSApp.isHidden, !NSApp.windows.contains(where: { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }) else { return }
        // Hiding gives the keyboard back to the app used before.
        if NSApp.isActive { NSApp.hide(nil) }
        NSApp.setActivationPolicy(.accessory)
    }

    /// mac-build-tools://run/ID opens that run's page. It starts nothing.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.scheme == "mac-build-tools" && $0.host() == "run" }),
              let id = UUID(uuidString: url.lastPathComponent) else { return }
        request.page = .run(id.uuidString)
        // A link that starts the app comes before it is ready, which then shows the window.
        if menuBar == nil { asked = true } else { showDashboard() }
    }

    /// An open app in a window of its own size, without the rest.
    private func showApp(_ run: TestRun, page: Dashboard.Page) {
        let window = window ?? makeDashboard()
        request.page = page
        focus.window = window
        focus.open(run)
        // It comes up in the right size, and does not shrink in front of the person.
        if !window.isVisible {
            window.contentView?.layoutSubtreeIfNeeded()
            focus.place(animate: false)
        }
        window.showSession()
    }

    func showDashboard() {
        (window ?? makeDashboard()).showSession()
    }

    private func makeDashboard() -> NSWindow {
        let view = Dashboard(runner: runner, power: power, cache: cache, monitor: menuBar?.monitor ?? ActivityMonitor(), store: store, macs: macs, mac: mac,
                             request: request, focus: focus,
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
    // Its window brings the Dock icon.
    app.setActivationPolicy(previewOnly && !unitPreview && !isolated && !background && !checkDisplay ? .regular : .accessory)
    let menu = NSMenu()
    let main = menu.addItem(withTitle: "Mac Build Tools", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    if !previewOnly && !background && !checkDisplay && !isolated {
        delegate.updater.install(in: submenu)
        submenu.addItem(.separator())
    }
    submenu.addItem(withTitle: "Quit Mac Build Tools", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    main.submenu = submenu
    let filing = menu.addItem(withTitle: "File", action: nil, keyEquivalent: "")
    let file = NSMenu(title: "File")
    file.addItem(withTitle: "Close Window", action: #selector(AppDelegate.closeWindow), keyEquivalent: "w").target = delegate
    filing.submenu = file
    // A viewer's window belongs to the desktop in it, which has shortcuts of its own.
    filing.isHidden = previewOnly || background || checkDisplay || isolated
    if filing.isHidden { file.removeAllItems() }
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
