import ServiceManagement
import SwiftUI

enum DisplayPolicy: String, CaseIterable {
    case system = "--allow-sleep", computer = "--keep-mac-awake"
    case display = "--keep-awake", dim = "--dim-display"

    var name: String {
        switch self {
        case .system: "Use system settings"
        case .computer: "Keep Mac awake, allow display sleep"
        case .display: "Keep display awake"
        case .dim: "Keep display awake and dim"
        }
    }

    var options: ProcessInfo.ActivityOptions {
        switch self {
        case .system: []
        case .computer: [.idleSystemSleepDisabled]
        case .display, .dim: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled]
        }
    }

    static func parse(_ flags: [String]) throws -> Self? {
        let policies = flags.compactMap(Self.init(rawValue:))
        guard policies.count <= 1 else { throw Failure("Choose one display mode.") }
        return policies.first
    }
}

@MainActor
final class HostPower: ObservableObject {
    @Published private(set) var login = SMAppService.Status.notRegistered
    @Published private(set) var locked: Bool?
    @Published var problem = ""
    @Published private(set) var policy = DisplayPolicy.system
    var changed: () -> Void = {}
    private var activity: NSObjectProtocol?
    private var monitor: Task<Void, Never>?
    private var shades = [NSPanel]()
    private var frames = [NSRect]()
    private var dimAfter = Date.distantFuture

    static func configureLogin(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            if service.status != .enabled && service.status != .requiresApproval { try service.register() }
        } else if service.status == .enabled || service.status == .requiresApproval {
            try service.unregister()
        }
    }

    func changeLogin(_ enabled: Bool) {
        do {
            try Self.configureLogin(enabled)
            problem = ""
        } catch { problem = error.localizedDescription }
        refresh()
        changed()
    }

    func refresh() {
        login = SMAppService.mainApp.status
        updateSession()
    }

    func start(override: DisplayPolicy?) {
        refresh()
        let saved = UserDefaults.standard.string(forKey: "displayPolicy").flatMap(DisplayPolicy.init(rawValue:))
        set(override ?? saved ?? .system, save: false)
    }

    func set(_ value: DisplayPolicy, save: Bool = true) {
        stop()
        policy = value
        defer { changed() }
        if save { UserDefaults.standard.set(value.rawValue, forKey: "displayPolicy") }
        if !value.options.isEmpty {
            activity = ProcessInfo.processInfo.beginActivity(options: value.options, reason: "Keep the Mac Build Tools host available")
        }
        dimAfter = Date().addingTimeInterval(30)
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = self?.tick() else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    private func updateSession() {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        if session?["kCGSSessionOnConsoleKey"] as? Bool == false { locked = true }
        else { locked = session?["CGSSessionScreenIsLocked"] as? Bool }
    }

    private func tick() -> Duration {
        if shades.isEmpty { updateSession() }
        guard policy == .dim else { return .seconds(5) }
        let input: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel, .flagsChanged, .leftMouseDragged]
        let idle = input.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
        let screens = NSScreen.screens
        let current = screens.map(\.frame)
        if locked == true || idle < 30 || Date() < dimAfter || current != frames {
            clearShades()
            frames = current
            return .seconds(1)
        }
        if shades.isEmpty {
            // A visual shade leaves the physical display settings unchanged.
            // Ignore input so normal interaction immediately reveals the desktop.
            for screen in screens {
                let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
                panel.backgroundColor = .black
                panel.alphaValue = 0.94
                panel.hasShadow = false
                panel.ignoresMouseEvents = true
                panel.hidesOnDeactivate = false
                panel.level = .screenSaver
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
                panel.orderFrontRegardless()
                shades.append(panel)
            }
        }
        return .milliseconds(100)
    }

    private func clearShades() {
        for panel in shades { panel.orderOut(nil) }
        shades.removeAll()
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        clearShades()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
}

/// What the switch for agents adds to Claude's and Codex's own settings.
struct HookChanges: Identifiable, Sendable {
    let id = UUID()
    let text: String
}

struct HookSheet: View {
    let changes: HookChanges
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Hook changes").font(.title3.weight(.semibold))
            Text("Choosing another Mac adds these to your settings on this Mac, and choosing This Mac removes them. Nothing else there is changed.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(changes.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }.background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 8))
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 640, height: 520)
    }
}

struct HostSettings: View {
    @ObservedObject var runner: NetworkRunner
    @ObservedObject var power: HostPower
    @ObservedObject var macs: PairedMacs
    @ObservedObject var store: RunStore
    @StateObject private var local = RemoteMac(name: nil)
    @State private var pairing = false
    @State private var managing = false
    @State private var hook: HookChanges?
    @State private var forgetting: PairedMacs.Mac?
    @State private var forgetProblem: String?
    /// Where agents' work goes, or would go once it is on.
    private var helper: String? { macs.agents ?? macs.chosen ?? macs.macs.first?.id }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings", detail: "Startup, display and pairing") {}
            Divider()
            Form {
                Section {
                    Toggle("Launch Mac Build Tools at login", isOn: Binding(
                        get: { power.login == .enabled || power.login == .requiresApproval }, set: power.changeLogin))
                    if power.login == .requiresApproval {
                        Button("Approve in Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    if !power.problem.isEmpty { Text(power.problem).foregroundStyle(.red) }
                } footer: {
                    Text("Accept work comes back on if it was on. Turn this on so the Mac also takes work after it restarts.").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
                Section {
                    Picker("While Mac Build Tools is open", selection: Binding(get: { power.policy }, set: { power.set($0) })) {
                        ForEach(DisplayPolicy.allCases, id: \.self) { Text($0.name).tag($0) }
                    }.pickerStyle(.inline)
                    Button("Lock Screen Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } footer: {
                    Text((power.policy == .dim ? "All screens darken after 30 seconds without input. Move the mouse to reveal them. The shade can appear in screenshots and does not lock the Mac. " : "")
                         + "Native UI tests need an unlocked desktop. Tart can run with the display asleep.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                Section("Macs that run your projects") {
                    ForEach(macs.macs) { mac in
                        HStack(spacing: 10) {
                            Text(mac.id).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(macs.status(mac, running: store.running)).foregroundStyle(.secondary)
                            Button("Forget") { forgetting = mac }.controlSize(.small)
                        }
                    }
                    Button("Add Mac") { pairing = true }
                }
                Section {
                    Picker("Run agents’ tests on", selection: Binding(get: { macs.agents }, set: { macs.sendAgents($0) })) {
                        Text("This Mac").tag(String?.none)
                        ForEach(macs.macs) { Text($0.id).tag(String?.some($0.id)) }
                    }.disabled(macs.settingAgents || macs.macs.isEmpty)
                    if let helper {
                        Button("Show Hook Changes") {
                            Task { hook = await Task.detached { HookChanges(text: (try? RunnerDiscovery.output(["agents", "--show", "--host", helper]))
                                .map { String(decoding: $0, as: UTF8.self) } ?? "Couldn’t read the changes.") }.value }
                        }
                    }
                    if !macs.agentsProblem.isEmpty { Text(macs.agentsProblem).foregroundStyle(.red).textSelection(.enabled) }
                } header: {
                    Text("Coding agents on this Mac")
                } footer: {
                    Text(macs.macs.isEmpty ? "Add a Mac first." : "Full tests, UI tests and Mac apps that Claude and Codex start run on the Mac you choose. Another Mac adds a hook and a skill to their settings here, and This Mac removes them. Codex asks you to trust the hook once. Your own Xcode always runs here.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                Section {
                    ForEach(runner.clients) { mac in
                        HStack {
                            Text(mac.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(mac.state).foregroundStyle(.secondary)
                            Picker("Role", selection: Binding(get: { RunnerRole(rawValue: mac.role ?? "") ?? .tester },
                                                              set: { runner.send("role", id: "\(mac.id):\($0.rawValue)") })) {
                                ForEach(RunnerRole.allCases, id: \.self) { Text($0.name).tag($0) }
                            }.labelsHidden().fixedSize().accessibilityLabel("Role of \(mac.name)")
                        }
                    }
                    if runner.active {
                        Button(runner.clients.isEmpty ? "Invite a Mac" : "Manage") { managing = true }.disabled(runner.address.isEmpty || runner.stopping)
                    } else {
                        Text("To invite a Mac, first turn on Accept work under This Mac.").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Macs that send work here")
                } footer: {
                    Text("A Viewer sees status, a Tester also runs tests, and an Admin also changes the options below from their Mac. Only pair Macs you trust. Their work runs as you and can reach your files. In a Tart VM it stays inside the VM. Closing the window keeps Accept work on.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                Section {
                    RunnerOptionRows(options: local.options ?? RunnerOptions(), enabled: !local.changing, change: local.change)
                    if !local.problem.isEmpty { Text(local.problem).foregroundStyle(.red) }
                    if runner.active {
                        Button("Clear Kept Files") { runner.send("clear") }
                        if !runner.problem.isEmpty { Text(runner.problem).foregroundStyle(.red) }
                    }
                } header: {
                    Text("How their work runs")
                }
            }.formStyle(.grouped).scrollContentBackground(.hidden).frame(maxWidth: 640).padding(.leading, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await local.refresh() }
        .sheet(item: $hook) { HookSheet(changes: $0) }
        .sheet(isPresented: $pairing) { PairSheet(macs: macs) }
        .sheet(isPresented: $managing) { RunnerPanel(runner: runner) }
        .alert("Forget \(forgetting?.id ?? "this Mac")?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
               presenting: forgetting) { mac in
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) { forgetProblem = PairSheet.run(["forget", mac.id]); if forgetProblem == nil, macs.chosen == mac.id { macs.choose(nil) }; macs.reload() }
        } message: { _ in
            Text("You’ll need a new invitation to send tests there again. To remove access completely, revoke this Mac on the other one too.")
        }
        .alert("Couldn’t forget this Mac", isPresented: Binding(get: { forgetProblem != nil }, set: { if !$0 { forgetProblem = nil } })) {
            Button("OK") {}
        } message: { Text(forgetProblem ?? "") }
        .onAppear { power.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in power.refresh() }
    }
}
