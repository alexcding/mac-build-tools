import AppKit
import Sparkle

/// Only the dashboard process owns Sparkle. CLI commands and test helpers never start it.
@MainActor final class AppUpdater: NSObject, SPUUpdaterDelegate, NSMenuItemValidation {
    private var controller: SPUStandardUpdaterController?
    var busy: () -> Bool = { false }
    /// What paired Macs are told: on, off where this copy can't update itself, or how an update is going.
    private(set) var state = "off" { didSet { if state != oldValue { changed() } } }
    var changed: () -> Void = {}
    private var ready: (() -> Void)?
    /// An admin asked for it, so it doesn't wait for the person to leave the window.
    private var asked = false
    private var starting = false
    /// The person's own choices, while an admin's update needs both on.
    private var choices: (checks: Bool, installs: Bool)?

    static func cameBack(_ defaults: UserDefaults = .standard) -> Bool {
        defer { defaults.removeObject(forKey: "updatedItself") }
        return defaults.bool(forKey: "updatedItself")
    }

    static func configured(_ info: [String: Any]) -> Bool {
        guard info["SUFeedURL"] as? String == "https://github.com/alexcding/mac-build-tools/releases/latest/download/appcast.xml",
              let key = info["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32,
              info["SURequireSignedFeed"] as? Bool == true,
              info["SUVerifyUpdateBeforeExtraction"] as? Bool == true else { return false }
        return true
    }

    func install(in menu: NSMenu) {
        guard Bundle.main.bundleURL.pathExtension == "app",
              Self.configured(Bundle.main.infoDictionary ?? [:]) else {
            menu.addItem(withTitle: "View Releases…", action: #selector(releases), keyEquivalent: "").target = self
            return
        }
        menu.addItem(withTitle: "Check for Updates…", action: #selector(check), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Automatically Check for Updates", action: #selector(toggle), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Automatically Install Updates", action: #selector(toggleInstall), keyEquivalent: "").target = self
    }

    func start() {
        guard Bundle.main.bundleURL.pathExtension == "app",
              Self.configured(Bundle.main.infoDictionary ?? [:]) else { return }
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        do {
            try updater.updater.start()
            controller = updater
            state = "on"
        } catch {
            NSLog("Unable to start the updater: %@", error.localizedDescription)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleInstall) {
            let enabled = controller?.updater.automaticallyChecksForUpdates == true
            item.state = enabled && controller?.updater.automaticallyDownloadsUpdates == true ? .on : .off
            return enabled
        }
        if item.action == #selector(toggle) {
            item.state = controller?.updater.automaticallyChecksForUpdates == true ? .on : .off
            return controller != nil
        }
        return item.action != #selector(check) || controller?.updater.canCheckForUpdates != false
    }

    @objc private func releases() {
        NSWorkspace.shared.open(URL(string: "https://github.com/alexcding/mac-build-tools/releases/latest")!)
    }

    @objc private func check() {
        guard let controller else { releases(); return }
        controller.checkForUpdates(nil)
    }

    @objc private func toggle() {
        controller?.updater.automaticallyChecksForUpdates.toggle()
    }

    @objc private func toggleInstall() {
        controller?.updater.automaticallyDownloadsUpdates.toggle()
    }

    /// Asked for from a paired Mac. Finds, downloads and installs the newest version without a question here.
    func install() {
        guard let updater = controller?.updater else { return }
        asked = true
        guard ready == nil, !starting else { return }
        starting = true
        state = "Checking for an update"
        Task {
            // The hourly check may be under way. One that waits for an answer on this Mac is left to the person.
            for _ in 0..<60 where updater.sessionInProgress && ready == nil { try? await Task.sleep(for: .seconds(1)) }
            starting = false
            guard ready == nil else { return }
            guard !updater.sessionInProgress else {
                asked = false
                state = "The update failed. A question about an update is open on that Mac."
                return
            }
            if choices == nil { choices = (updater.automaticallyChecksForUpdates, updater.automaticallyDownloadsUpdates) }
            updater.automaticallyChecksForUpdates = true
            updater.automaticallyDownloadsUpdates = true
            updater.checkForUpdatesInBackground()
        }
    }

    private func restore() {
        guard let choices, let updater = controller?.updater else { return }
        updater.automaticallyDownloadsUpdates = choices.installs
        updater.automaticallyChecksForUpdates = choices.checks
        self.choices = nil
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        if asked { state = "Downloading \(item.displayVersionString)" }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor check: SPUUpdateCheck, error: (any Error)?) {
        let none = (error as NSError?).map { $0.domain == SUSparkleErrorDomain && $0.code == Int(SUError.noUpdateError.rawValue) } ?? true
        // One that is waiting to go in ends this way only when it failed.
        guard !starting, ready == nil || !none else { return }
        if ready != nil { UserDefaults.standard.removeObject(forKey: "updatedItself") }
        ready = nil
        restore()
        // What an hourly check could not do, it tries again.
        state = none || !asked ? "on" : "The update failed. \(error?.localizedDescription ?? "")"
        asked = false
    }

    /// Someone is using the window. One left in front holds nothing up.
    private var used: Bool {
        NSApp.isActive && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) < 300
    }

    /// Downloaded and checked. It goes in once nothing runs and nobody is using the window.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock install: @escaping () -> Void) -> Bool {
        ready = install
        state = "Waiting to install \(item.displayVersionString)"
        Task { [weak self] in
            while let self, self.ready != nil, self.busy() || (self.used && !self.asked) { try? await Task.sleep(for: .seconds(5)) }
            guard let self, self.ready != nil else { return }
            self.restore()
            self.state = "Installing \(item.displayVersionString)"
            UserDefaults.standard.set(true, forKey: "updatedItself")
            install()
        }
        return true
    }

    /// Started from the menu while something runs here. That ends first.
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock install: @escaping () -> Void) -> Bool {
        guard ready == nil, busy() else { return false }
        state = "Waiting to install \(item.displayVersionString)"
        Task { [weak self] in
            while let self, self.busy() { try? await Task.sleep(for: .seconds(5)) }
            install()
        }
        return true
    }
}
