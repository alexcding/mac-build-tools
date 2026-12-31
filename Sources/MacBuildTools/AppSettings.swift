import Foundation

/// The app's settings and folders. Until 0.3.6 they had the project's first name.
enum AppSettings {
    static let id = "com.alexcding.macbuildtools"
    static let earlier = "org.testrelay.desktop"

    /// What the app saved, for a command that runs outside it.
    static func saved() -> [String: Any] { UserDefaults.standard.persistentDomain(forName: id) ?? [:] }

    /// Each start of the packaged app or `mbt` looks, before anything opens a file. Only the first finds something.
    static func move() {
        guard Bundle.main.bundleIdentifier == id else { return }
        moveSettings()
        moveFolders(in: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func moveSettings(_ defaults: UserDefaults = .standard, id: String = id, earlier: String = earlier) {
        guard let old = defaults.persistentDomain(forName: earlier), !old.isEmpty else { return }
        var next = defaults.persistentDomain(forName: id) ?? [:]
        // 0.3.5 had brought them along, and what changed since is kept.
        if next["movedSettings"] == nil { next.merge(old) { new, _ in new } }
        next["movedSettings"] = nil
        defaults.setPersistentDomain(next, forName: id)
        defaults.removePersistentDomain(forName: earlier)
    }

    /// Moves everything, deletes nothing. A folder that is in the way at the new place is left alone, and so is the old one.
    static func moveFolders(in home: URL) {
        let files = FileManager.default
        let library = home.appendingPathComponent("Library")
        let support = library.appendingPathComponent("Application Support/TestRelay")
        // VM images were kept in Documents without asking. They stay there, as the folder the person chose.
        if files.fileExists(atPath: support.path) {
            let images = home.appendingPathComponent("Documents/TestRelay/VMs").path, choice = support.appendingPathComponent("vm-folder")
            if files.fileExists(atPath: images), !files.fileExists(atPath: choice.path) {
                try? images.write(to: choice, atomically: true, encoding: .utf8)
            }
        }
        let pairs = [("Application Support/TestRelay", "Application Support/MacBuildTools"), ("Developer/TestRelay", "Developer/MacBuildTools"),
                     ("Logs/TestRelay", "Logs/MacBuildTools"), ("Caches/" + earlier, "Caches/" + id)]
        var moved: [(String, String)] = []
        for (old, new) in pairs {
            let from = library.appendingPathComponent(old), to = library.appendingPathComponent(new)
            guard files.fileExists(atPath: from.path) else { continue }
            if (try? files.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil,
               rename(from.path, to.path) != 0 {
                // The system may have made the new one already.
                for name in (try? files.contentsOfDirectory(atPath: from.path)) ?? [] {
                    _ = renamex_np(from.appendingPathComponent(name).path, to.appendingPathComponent(name).path, UInt32(RENAME_EXCL))
                }
                rmdir(from.path)
            }
            if !files.fileExists(atPath: from.path) { moved.append((from.path + "/", to.path + "/")) }
        }
        guard !moved.isEmpty else { return }
        // Runs, chosen locations and folders waiting to be cleaned up name full paths.
        let network = library.appendingPathComponent("Application Support/MacBuildTools/Network")
        for folder in ["", "Runs", "Host", "Local"] {
            let place = folder.isEmpty ? network : network.appendingPathComponent(folder)
            for file in (try? files.contentsOfDirectory(at: place, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "json" {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                let next = moved.reduce(text) { text, pair in
                    text.replacingOccurrences(of: pair.0, with: pair.1)
                        .replacingOccurrences(of: pair.0.replacingOccurrences(of: "/", with: "\\/"), with: pair.1.replacingOccurrences(of: "/", with: "\\/"))
                }
                guard next != text else { continue }
                let rights = try? files.attributesOfItem(atPath: file.path)
                try? next.write(to: file, atomically: true, encoding: .utf8)
                if let rights { try? files.setAttributes([.posixPermissions: rights[.posixPermissions] ?? 0o600, .modificationDate: rights[.modificationDate] ?? Date()], ofItemAtPath: file.path) }
            }
        }
    }
}
