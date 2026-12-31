import Foundation

/// The app's own settings, by its bundle ID. Until 0.3.5 that was another one.
enum AppSettings {
    static let id = "com.alexcding.macbuildtools"
    static let earlier = "org.testrelay.desktop"

    /// What the app saved, for a command that runs outside it.
    static func saved(_ defaults: UserDefaults = .standard, id: String = id, earlier: String = earlier) -> [String: Any] {
        defaults.persistentDomain(forName: id) ?? defaults.persistentDomain(forName: earlier) ?? [:]
    }

    /// Brings the earlier settings along once. They stay where they were too.
    static func move(_ defaults: UserDefaults = .standard, id: String = id, earlier: String = earlier, app: String? = Bundle.main.bundleIdentifier) {
        guard app == id, defaults.persistentDomain(forName: id)?["movedSettings"] == nil else { return }
        var next = defaults.persistentDomain(forName: earlier) ?? [:]
        next.merge(defaults.persistentDomain(forName: id) ?? [:]) { _, new in new }
        next["movedSettings"] = true
        defaults.setPersistentDomain(next, forName: id)
    }
}
