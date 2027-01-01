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
                panel.canHide = false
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
            Text("The switch adds these to Claude’s and Codex’s settings on this Mac, and turning it off removes them. Nothing else there is changed. Codex asks you to trust the hook once.")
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
    @Binding var copying: Bool
    @StateObject private var local = RemoteMac(name: nil)
    @State private var pairing = false
    @State private var folders = false
    @State private var options: PairedMacs.Mac?
    @State private var forgetting: PairedMacs.Mac?
    @State private var forgetProblem: String?
    @State private var removing: NetworkRunner.Client?
    @State private var pictures = AppPicture.allowed
    @State private var clicks = AppInputPoster.allowed

    private func footer(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings", detail: "For this Mac") {}
            Divider()
            Form {
                Section {
                    Toggle("Open at login", isOn: Binding(
                        get: { power.login == .enabled || power.login == .requiresApproval }, set: power.changeLogin))
                    if power.login == .requiresApproval {
                        Button("Approve in Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    if !power.problem.isEmpty { Text(power.problem).foregroundStyle(.red) }
                    Picker("While this app is open", selection: Binding(get: { power.policy }, set: { power.set($0) })) {
                        ForEach(DisplayPolicy.allCases, id: \.self) { Text($0.name).tag($0) }
                    }
                } footer: {
                    if power.policy == .dim { footer("All screens darken after 30 seconds without input. Move the mouse to reveal them. This does not lock the Mac.") }
                }
                Section("Macs this one uses") {
                    ForEach(macs.macs) { mac in
                        HStack(spacing: 10) {
                            Text(mac.id).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(macs.status(mac, running: store.running)).foregroundStyle(.secondary)
                            Button("Options…") { options = mac }.controlSize(.small)
                            Button("Remove") { forgetting = mac }.controlSize(.small)
                        }
                    }
                    Button("Add a Mac…") { pairing = true }
                }
                clients
                if !runner.clients.isEmpty { work }
            }.formStyle(.grouped).scrollContentBackground(.hidden).frame(maxWidth: 640).padding(.leading, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await local.refresh() }
        .sheet(isPresented: $pairing) { PairSheet(macs: macs) }
        .sheet(item: $options) { RemoteOptions(name: $0.id) }
        .sheet(isPresented: $folders) {
            VStack(spacing: 14) {
                DisposablePanel(copying: $copying, sharing: runner.active)
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { folders = false }.keyboardShortcut(.cancelAction).disabled(copying)
                }
            }.padding(22).frame(width: 660, height: 560)
        }
        .alert("Remove \(forgetting?.id ?? "this Mac")?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
               presenting: forgetting) { mac in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { forgetProblem = PairSheet.run(["forget", mac.id]); macs.reload() }
        } message: { _ in
            Text("You’ll need a new invitation to use it again. To end its access completely, remove this Mac on the other one too.")
        }
        .alert("Couldn’t remove this Mac", isPresented: Binding(get: { forgetProblem != nil }, set: { if !$0 { forgetProblem = nil } })) {
            Button("OK") {}
        } message: { Text(forgetProblem ?? "") }
        .alert("Remove \(removing?.name ?? "this Mac")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { client in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { runner.send("revoke", id: client.id) }
        } message: { client in
            Text("This stops what \(client.name) has running here and deletes its project copies. It needs a new invitation to come back.")
        }
        .onAppear { power.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            power.refresh()
            pictures = AppPicture.allowed
            clicks = AppInputPoster.allowed
        }
    }

    // MARK: Macs that can use this one

    private var clients: some View {
        Section {
            if runner.undecided {
                HStack {
                    Text("Macs paired earlier are waiting. Can they use this Mac?")
                    Spacer()
                    Button("Remove Them") { runner.decide(keep: false) }
                    Button("Allow") { runner.decide(keep: true) }
                }.controlSize(.small)
            }
            ForEach(runner.clients) { mac in
                HStack {
                    Text(mac.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if mac.state != "Ready" { Text(mac.state).foregroundStyle(.secondary) }
                    Picker("Role", selection: Binding(get: { RunnerRole(rawValue: mac.role ?? "") ?? .tester },
                                                      set: { runner.send("role", id: "\(mac.id):\($0.rawValue)") })) {
                        ForEach(RunnerRole.allCases, id: \.self) { Text($0.name).tag($0) }
                    }.labelsHidden().fixedSize().accessibilityLabel("Role of \(mac.name)")
                    Button("Remove") { removing = mac }.controlSize(.small)
                }
            }
            if runner.clients.isEmpty && !runner.undecided { Text("None yet").foregroundStyle(.secondary) }
            if !runner.invitation.isEmpty {
                HStack {
                    Text("Paste it on the other Mac, under Add a Mac")
                    Spacer()
                    Button("Cancel") { runner.send("close") }
                    Button(runner.copied ? "Copied" : "Copy Invitation") { runner.copyInvitation() }.buttonStyle(.borderedProminent)
                }.controlSize(.small)
            } else {
                Button(runner.inviting ? "Making an Invitation…" : "Invite a Mac…") { runner.invite() }
                    .disabled(runner.inviting || runner.stopping || runner.undecided)
            }
            if !runner.problem.isEmpty { Text(runner.problem).foregroundStyle(.red).textSelection(.enabled) }
            if !runner.clients.isEmpty {
                if !pictures {
                    permission("They can’t see an app they open here yet", "Allow Screen Recording") { HostAccess.screen.press(); pictures = HostAccess.screen.allowed }
                }
                if !clicks {
                    permission("They can’t click and type in that app yet", "Allow Accessibility") {
                        HostAccess.input.press()
                        clicks = HostAccess.input.allowed
                    }
                }
            }
        } header: {
            Text("Macs that can use this one")
        } footer: {
            footer("An invitation works once, for five minutes. A paired Mac’s code runs as you and can reach your files, so invite only Macs you trust. "
                   + (runner.clients.isEmpty ? "With none here, this Mac takes no connections." : "A Viewer only looks, a Tester runs work, an Admin also changes the options. Quit this app to pause them all."))
        }
    }

    private func permission(_ text: String, _ button: String, _ allow: @escaping () -> Void) -> some View {
        HStack {
            Text(text)
            Spacer()
            Button(button, action: allow).controlSize(.small)
        }
    }

    private var work: some View {
        Section("How their work runs here") {
            RunnerOptionRows(options: local.options ?? RunnerOptions(), enabled: !local.changing, change: local.change)
            if !local.problem.isEmpty { Text(local.problem).foregroundStyle(.red) }
            HStack {
                Button("Test Folders…") { folders = true }
                Button("Clear Kept Files") { runner.send("clear") }
            }
        }
    }
}
