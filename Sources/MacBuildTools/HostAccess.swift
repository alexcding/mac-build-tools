import AppKit

/// What macOS has to allow before another Mac can see and use an app it opens here.
enum HostAccess: String, CaseIterable {
    // Accessibility counts at once. Screen Recording has macOS restart the app, so it comes last.
    case input = "askedAccessibility", screen = "askedScreenRecording"

    var allowed: Bool { self == .input ? AppInputPoster.allowed : AppPicture.allowed }

    /// Asking puts this app in the list in System Settings. macOS often shows no dialog with it, so the list itself is opened:
    /// for Accessibility each time, and for Screen Recording once its dialog, which is shown a single time, has been.
    func ask(again: Bool) {
        let given = self == .input ? AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) : CGRequestScreenCaptureAccess()
        if !given, self == .input || again { NSWorkspace.shared.open(settings) }
    }

    var settings: URL { URL(string: "x-apple.systempreferences:com.apple.preference.security?" + (self == .input ? "Privacy_Accessibility" : "Privacy_ScreenCapture"))! }

    /// Asked for with a button.
    func press(defaults: UserDefaults = .standard) {
        let before = defaults.bool(forKey: rawValue)
        defaults.set(true, forKey: rawValue)
        ask(again: before)
    }
}

/// Asks by itself, once for each, as soon as another Mac is paired to use this one.
@MainActor final class HostAccessAsker {
    private let defaults: UserDefaults
    private let allowed: (HostAccess) -> Bool
    private let prompt: (HostAccess) -> Void
    private let wait: Duration
    private var asking: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, wait: Duration = .seconds(60), allowed: @escaping (HostAccess) -> Bool = { $0.allowed }, prompt: @escaping (HostAccess) -> Void = { $0.ask(again: false) }) {
        self.defaults = defaults; self.wait = wait; self.allowed = allowed; self.prompt = prompt
    }

    func paired() {
        guard asking == nil else { return }
        asking = Task {
            defer { asking = nil }
            for access in HostAccess.allCases where !allowed(access) && !defaults.bool(forKey: access.rawValue) {
                defaults.set(true, forKey: access.rawValue)
                prompt(access)
                // One dialog at a time. One that is turned down tells nobody, so the next waits no longer than this.
                let end = ContinuousClock.now + wait
                while !allowed(access), ContinuousClock.now < end { do { try await Task.sleep(for: min(wait, .seconds(1))) } catch { return } }
            }
        }
    }
}
