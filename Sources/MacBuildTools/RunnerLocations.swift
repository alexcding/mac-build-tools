import Foundation

/// Only local preferences. No path in this file comes from a test submission.
struct RunnerLocations {
    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MacBuildTools/Network/locations.json")
    static let removed = "removed"
    static var entries: [Entry] { groups.flatMap(\.1) }

    struct Entry: Identifiable {
        var kept: Bool { id == "xcode" || id == "results" }
        var optional: Bool { id == "archives" || id == "exports" }
        var removalHint: String {
            if optional { return "Stop creating this folder and providing its build variable." }
            if kept { return "Use the default and remove this row from the list." }
            return "Remove this row and use the runner’s private default for future tests."
        }
        let id: String
        let label: String
        let fallback: String

        init(_ id: String, _ label: String, _ fallback: String) {
            self.id = id
            self.label = label
            self.fallback = fallback
        }
    }
    static let groups: [(String, [Entry])] = [
        ("On the test host", [
            .init("xcode", "Xcode", "System selection"),
            .init("sessions", "Test workspace", "MacBuildTools › Network › Host › Sessions.noindex"),
            .init("home", "Temporary home", "Session › home"),
            .init("temp", "Temporary files", "Session › tmp")
        ]),
        ("Build and index", [
            .init("derived", "DerivedData", "Session › DerivedData"),
            .init("products", "Build products", "DerivedData › Build › Products"),
            .init("intermediates", "Intermediates", "DerivedData › Build › Intermediates.noindex"),
            .init("staging", "Install staging", "Session › Install")
        ]),
        ("Dependencies and caches", [
            .init("checkouts", "Package checkouts", "Session › SourcePackages"),
            .init("packages", "Package cache", "Session › PackageCache"),
            .init("modules", "Module cache", "DerivedData › ModuleCache.noindex"),
            .init("compilation", "Compilation cache", "DerivedData › CompilationCache.noindex"),
            .init("cache", "Developer tools cache", "Session › Caches")
        ]),
        ("Build scripts", [
            .init("archives", "Archives", "Session › Archives"),
            .init("exports", "Exports", "Session › Exports")
        ]),
        ("On the sending Mac", [
            .init("results", "Saved test results", "~/Library/Developer/MacBuildTools/Results")
        ])
    ]

    // Display the private parent without inventing a concrete run ID.
    static func localPath(_ item: Entry, _ overrides: [String: String]) -> String {
        let overrides = overrides.filter { $0.value != removed }
        if item.kept { return overrides[item.id] ?? item.fallback }
        let parent = overrides["sessions"] ?? "~/Library/Application Support/MacBuildTools/Network/Local/Sessions.noindex"
        let root = parent + "/<test-run-id>"
        if item.id == "sessions" { return root }
        let suffix = item.fallback.components(separatedBy: " › ").dropFirst().joined(separator: "/")
        if let custom = overrides[item.id] {
            return custom + "/<test-run-id>/" + (suffix as NSString).lastPathComponent
        }
        if item.fallback.hasPrefix("DerivedData › ") {
            let base = overrides["derived"].map { $0 + "/<test-run-id>" } ?? "Test run"
            return base + "/DerivedData/" + suffix
        }
        return "Test run/" + suffix
    }

    static func read(from file: URL = file) throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
    }

    static func save(_ selection: [String: String], replacing original: [String: String], to file: URL = file) throws {
        guard try read(from: file) == original else {
            throw Failure("Another process changed these locations. Reopen Locations to load the new settings.")
        }
        let files = FileManager.default
        for (_, group) in groups {
            for item in group {
                guard let path = selection[item.id], path != removed, path != original[item.id] else { continue }
                var folder: ObjCBool = false
                guard path.hasPrefix("/"), !path.contains("\n"),
                      files.fileExists(atPath: path, isDirectory: &folder), folder.boolValue else {
                    throw Failure("Choose an available folder for \(item.label).")
                }
                if item.id == "xcode" {
                    guard path.hasSuffix(".app"), files.isExecutableFile(atPath: path + "/Contents/Developer/usr/bin/xcodebuild") else {
                        throw Failure("Choose an installed copy of Xcode.")
                    }
                } else if !files.isWritableFile(atPath: path) || !files.isExecutableFile(atPath: path) {
                    throw Failure("Choose a writable folder for \(item.label).")
                }
            }
        }
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(selection).write(to: file, options: .atomic)
    }
}
