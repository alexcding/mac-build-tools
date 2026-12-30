import AppKit
import Sparkle

/// Only the dashboard process owns Sparkle. CLI commands and test helpers never start it.
@MainActor final class AppUpdater: NSObject, SPUUpdaterDelegate, NSMenuItemValidation {
    private var controller: SPUStandardUpdaterController?
    var busy: () -> Bool = { false }

    static func configured(_ info: [String: Any]) -> Bool {
        guard info["SUFeedURL"] as? String == "https://github.com/alexcding/mac-test-relay/releases/latest/download/appcast.xml",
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
        NSWorkspace.shared.open(URL(string: "https://github.com/alexcding/mac-test-relay/releases/latest")!)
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

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        !busy()
    }
}
