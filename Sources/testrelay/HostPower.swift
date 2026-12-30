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

struct HostSettings: View {
    @ObservedObject var power: HostPower
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Startup and display").font(.headline)
            Toggle("Launch Mac Build Tools at login", isOn: Binding(
                get: { power.login == .enabled || power.login == .requiresApproval }, set: power.changeLogin))
            if power.login == .requiresApproval {
                Button("Approve in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }
            if !power.problem.isEmpty { Text(power.problem).foregroundStyle(.red) }
            Text("Network sharing stays off until you start it.").font(.callout).foregroundStyle(.secondary)
            Divider()
            Picker("While Mac Build Tools is open", selection: Binding(get: { power.policy }, set: { power.set($0) })) {
                ForEach(DisplayPolicy.allCases, id: \.self) { Text($0.name).tag($0) }
            }.pickerStyle(.radioGroup)
            if power.policy == .dim {
                Text("All screens darken after 30 seconds without input. Move the mouse to reveal them. The shade can appear in screenshots and does not lock the Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("Native UI tests need an unlocked desktop. Screen lock policies still apply. Tart can run with the display asleep.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Lock Screen settings…") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
        }.padding(20).frame(width: 345).fixedSize(horizontal: false, vertical: true)
        .onAppear { power.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in power.refresh() }
    }
}
