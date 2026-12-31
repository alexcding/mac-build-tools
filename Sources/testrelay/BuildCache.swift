import CryptoKit
import Darwin
import Foundation

/// Seed private checkouts without ever replacing a worktree's existing packages.
struct BuildCache: Sendable {
    // Foundation shortens /private/var to /var, while Git records the physical path.
    static func physical(_ url: URL) -> URL {
        guard let ptr = realpath(url.path, nil) else { return url }
        defer { free(ptr) }
        return URL(fileURLWithPath: String(cString: ptr))
    }

    let derived: URL
    let storage: CacheStorage
    let toolchain: Data?
    static func version() -> Data? {
        let selected = URL(fileURLWithPath: "/var/db/xcode_select_link")
        let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
            .map { URL(fileURLWithPath: $0) }
            ?? (FileManager.default.fileExists(atPath: selected.path) ? selected.resolvingSymlinksInPath() : URL(fileURLWithPath: "/Applications/Xcode.app"))
        let app = developer.pathExtension == "app" ? developer : developer.deletingLastPathComponent().deletingLastPathComponent()
        return try? Data(contentsOf: app.appendingPathComponent("Contents/version.plist"))
    }

    init(derived: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Developer/Xcode/DerivedData"),
         storage: CacheStorage = .standard, toolchain: Data? = Self.version()) {
        self.storage = storage
        self.toolchain = toolchain
        self.derived = Self.physical(derived)
    }

    // Xcode's default DerivedData suffix encodes each big-endian half in base 26.
    func folder(_ project: URL) -> URL {
        let path = project.path
        let spelling = path.hasPrefix("/private/tmp/") || path.hasPrefix("/private/var/") ? String(path.dropFirst(8)) : path
        let bytes = Array(Insecure.MD5.hash(data: Data(spelling.utf8)))
        var suffix = ""
        for start in [0, 8] {
            var n = bytes[start..<(start + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            var letters = ""
            for _ in 0..<14 {
                letters.insert(Character(UnicodeScalar(UInt8(n % 26) + 97)), at: letters.startIndex)
                n /= 26
            }
            suffix += letters
        }
        return derived.appendingPathComponent(project.deletingPathExtension().lastPathComponent.replacingOccurrences(of: " ", with: "_") + "-" + suffix)
    }

    func lock(_ project: URL) -> URL {
        let workspace = project.pathExtension == "xcodeproj" ? project.appendingPathComponent("project.xcworkspace") : project
        return workspace.appendingPathComponent("xcshareddata/swiftpm/Package.resolved")
    }

    private func directoryEntries(_ dir: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    }

    func peers(_ project: URL) throws -> [URL] {
        var root = project.deletingLastPathComponent()
        while root.path != "/" && !FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) {
            root.deleteLastPathComponent()
        }
        let git = root.appendingPathComponent(".git")
        guard root.path != "/", (try? git.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw Failure("Choose the project in the main Git checkout.")
        }
        let entries = git.appendingPathComponent("worktrees")
        guard FileManager.default.fileExists(atPath: entries.path) else { return [] }
        let relative = String(project.path.dropFirst(root.path.count + 1))
        return try directoryEntries(entries).compactMap { entry in
            guard let path = try? String(contentsOf: entry.appendingPathComponent("gitdir"), encoding: .utf8)
                .trimmingCharacters(in: .newlines), path.hasPrefix("/"), path.hasSuffix("/.git"),
                let back = try? String(contentsOfFile: path, encoding: .utf8),
                back.trimmingCharacters(in: .newlines) == "gitdir: " + entry.path else { return nil }
            let peer = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(relative)
            guard Self.physical(peer).path == peer.path, FileManager.default.fileExists(atPath: peer.path) else { return nil }
            return peer
        }
    }

    // Import once. Never descend into Xcode bundles, generated dependencies or linked worktrees.
    func discover(in directory: URL) -> [URL] {
        let fm = FileManager.default
        let skip: Set<String> = ["Pods", "Carthage", "node_modules", "DerivedData", "SourcePackages", "build"]
        var found: [URL] = []
        guard let files = fm.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                        options: [.skipsHiddenFiles]) else { return [] }
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            if ["xcworkspace", "xcodeproj"].contains(file.pathExtension) {
                files.skipDescendants()
                if fm.fileExists(atPath: lock(file).path), (try? peers(file)) != nil { found.append(file) }
            } else if skip.contains(file.lastPathComponent) || ["app", "framework", "xcframework"].contains(file.pathExtension) {
                files.skipDescendants()
            } else {
                var directory: ObjCBool = false
                if fm.fileExists(atPath: file.appendingPathComponent(".git").path, isDirectory: &directory), !directory.boolValue {
                    files.skipDescendants()
                }
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    func prepareSelected(_ target: URL, registered: [String]) throws -> Int {
        let target = Self.physical(target)
        for path in registered {
            let main = URL(fileURLWithPath: path)
            guard main.lastPathComponent == target.lastPathComponent,
                  let linked = try? peers(main), linked.contains(where: { $0.path == target.path }) else { continue }
            return try prepare(main, only: target)
        }
        return 0
    }

    func prepare(_ project: URL, only selected: URL? = nil) throws -> Int {
        let fm = FileManager.default
        let live = folder(project).appendingPathComponent("SourcePackages")
        guard let pins = try? Data(contentsOf: lock(project)), !pins.isEmpty else {
            throw Failure("A shared Package.resolved is required for package reuse.")
        }
        let entry = toolchain.map { storage.entry(project: project, pins: pins, toolchain: $0) }
        var count = 0
        for peer in try peers(project) {
            if let selected, selected.path != peer.path { continue }
            let target = folder(peer).appendingPathComponent("SourcePackages")
            guard !fm.fileExists(atPath: target.path), (try? Data(contentsOf: lock(peer))) == pins else { continue }
            if let entry, let saved = storage.snapshot(entry) {
                let source = entry.appendingPathComponent("SourcePackages")
                if (try? seed(source, target, project: project, peer: peer, pins: pins,
                              origin: saved.origin, archive: nil)) == true {
                    count += 1
                    storage.countPrepared()
                    continue
                }
            }
            guard fm.fileExists(atPath: live.appendingPathComponent("workspace-state.json").path) else {
                throw Failure("Resolve packages in the main checkout using Xcode’s default Derived Data location.")
            }
            if try seed(live, target, project: project, peer: peer, pins: pins,
                        origin: live.path, archive: entry) {
                count += 1
                storage.countPrepared()
            }
        }
        return count
    }

    struct Worktree: Identifiable, Equatable, Sendable {
        enum State: Equatable, Sendable {
            /// Packages are in place and match the main checkout.
            case ready
            /// Xcode resolved this worktree's own versions.
            case own
            /// Other versions, by package name. Nothing is copied.
            case differs([String])
            case waiting
        }
        let project: String
        let name: String
        let state: State
        let prepared: Date?
        var id: String { project }
    }

    struct Status: Equatable, Sendable {
        var packages = 0
        var worktrees: [Worktree] = []
        var ready: Int { worktrees.filter { $0.state == .ready || $0.state == .own }.count }
    }

    /// What the app shows for a project. Reads only small files, never runs Git and changes nothing.
    func status(_ project: URL) throws -> Status {
        let pins = try? Data(contentsOf: lock(project))
        let mine = pins.flatMap(Self.versions) ?? [:]
        let worktrees = try peers(project).map { peer -> Worktree in
            let values = try? folder(peer).appendingPathComponent("SourcePackages")
                .resourceValues(forKeys: [.creationDateKey, .isDirectoryKey])
            let theirs = try? Data(contentsOf: lock(peer))
            let state: Worktree.State
            if values?.isDirectory == true {
                state = theirs == pins ? .ready : .own
            } else if theirs == pins, pins != nil {
                state = .waiting
            } else {
                let other = theirs.flatMap(Self.versions) ?? [:]
                state = .differs(Set(mine.keys).union(other.keys).filter { mine[$0] != other[$0] }.sorted())
            }
            return Worktree(project: peer.path, name: Self.branch(of: peer), state: state, prepared: values?.creationDate)
        }
        return Status(packages: mine.count,
                      worktrees: worktrees.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    private static func versions(_ pins: Data) -> [String: String]? {
        guard let list = try? JSONDecoder().decode(Lockfile.self, from: pins).pins else { return nil }
        let pairs = list.enumerated().map { ($1.identity ?? "package \($0 + 1)", $1.state.revision ?? "") }
        return Dictionary(pairs) { first, _ in first }
    }

    /// The branch checked out where the project is, or its folder's name.
    static func branch(of project: URL) -> String {
        var root = project.deletingLastPathComponent()
        while root.path != "/" && !FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) {
            root.deleteLastPathComponent()
        }
        let own = (try? String(contentsOf: root.appendingPathComponent(".git/HEAD"), encoding: .utf8)) ?? ""
        if own.hasPrefix("ref: refs/heads/") { return own.dropFirst(16).trimmingCharacters(in: .newlines) }
        if let link = try? String(contentsOf: root.appendingPathComponent(".git"), encoding: .utf8), link.hasPrefix("gitdir: ") {
            let git = URL(fileURLWithPath: link.dropFirst(8).trimmingCharacters(in: .newlines))
            let head = (try? String(contentsOf: git.appendingPathComponent("HEAD"), encoding: .utf8)) ?? ""
            if head.hasPrefix("ref: refs/heads/") { return head.dropFirst(16).trimmingCharacters(in: .newlines) }
        }
        return root.lastPathComponent
    }

    private struct Lockfile: Decodable {
        struct Pin: Decodable {
            struct State: Decodable { let revision: String? }
            let identity: String?
            let state: State
        }
        let pins: [Pin]
    }

    private func seed(_ source: URL, _ target: URL, project: URL, peer: URL, pins: Data, origin: String, archive: URL?) throws -> Bool {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        guard Self.physical(parent).path == parent.path, Self.physical(source).path == source.path else {
            throw Failure("Use a standard Xcode package directory.")
        }
        let stage = parent.appendingPathComponent(".testrelay-" + UUID().uuidString)
        guard clonefile(source.path, stage.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
            throw Failure("APFS clone failed: " + String(cString: strerror(errno)))
        }
        defer { try? fm.removeItem(at: stage) }
        let checkouts = stage.appendingPathComponent("checkouts")
        let repos = stage.appendingPathComponent("repositories")
        let locked = try JSONDecoder().decode(Lockfile.self, from: pins).pins
        let revisions = Set(locked.compactMap(\.state.revision))
        guard revisions.count == locked.count, Self.physical(checkouts).path == checkouts.path else {
            throw Failure("Only resolved Git packages are supported.")
        }
        let folders = try directoryEntries(checkouts)
        guard !folders.isEmpty, folders.count == revisions.count else {
            throw Failure("Only resolved Git packages are supported.")
        }
        var seen = Set<String>()
        for checkout in folders {
            guard Self.physical(checkout).path == checkout.path else { throw Failure("Unexpected package symlink.") }
            // SwiftPM uses absolute paths for checkout alternates and local Git remotes.
            for relative in [".git/objects/info/alternates", ".git/config"] {
                let file = checkout.appendingPathComponent(relative)
                guard Self.physical(file).path == file.path else { throw Failure("Unexpected package symlink.") }
                if !fm.fileExists(atPath: file.path) && relative.hasSuffix("alternates") { continue }
                let text = try String(contentsOf: file, encoding: .utf8)
                let changed = text.replacingOccurrences(of: origin + "/repositories/", with: repos.path + "/")
                if relative.hasSuffix("alternates") && !changed.split(separator: "\n").allSatisfy({
                    let path = String($0)
                    return path.hasPrefix(repos.path + "/") && Self.physical(URL(fileURLWithPath: path)).path == path
                        && !path.contains("/../") && fm.fileExists(atPath: path)
                }) {
                    throw Failure("This checkout depends on an external Git store.")
                }
                if changed != text { try changed.write(to: file, atomically: true, encoding: .utf8) }
            }
            let revision = try git(checkout, ["rev-parse", "HEAD"])
            guard revisions.contains(revision), try git(checkout, ["status", "--porcelain", "--untracked-files=normal", "--ignored", "--ignore-submodules=none"]).isEmpty else {
                throw Failure("Package checkout differs from Package.resolved. Resolve packages again.")
            }
            seen.insert(revision)
            for relative in [".git/objects/info/alternates", ".git/config"] {
                let file = checkout.appendingPathComponent(relative)
                guard fm.fileExists(atPath: file.path) else { continue }
                let text = try String(contentsOf: file, encoding: .utf8)
                try text.replacingOccurrences(of: stage.path + "/", with: target.path + "/")
                    .write(to: file, atomically: true, encoding: .utf8)
            }
        }
        // SwiftPM stores absolute binary artifact paths, including in retained snapshots.
        let state = stage.appendingPathComponent("workspace-state.json")
        guard Self.physical(state).path == state.path,
              var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any]
        else { throw Failure("Invalid Swift package state.") }
        if var object = manifest["object"] as? [String: Any], var artifacts = object["artifacts"] as? [[String: Any]] {
            for index in artifacts.indices {
                guard let path = artifacts[index]["path"] as? String, path.hasPrefix(origin + "/artifacts/") else {
                    throw Failure("External binary artifact.")
                }
                let relative = String(path.dropFirst(origin.count + 1))
                let clone = stage.appendingPathComponent(relative)
                guard fm.fileExists(atPath: clone.path), Self.physical(clone).path.hasPrefix(stage.path + "/artifacts/")
                else { throw Failure("Missing package artifact.") }
                artifacts[index]["path"] = target.appendingPathComponent(relative).path
            }
            object["artifacts"] = artifacts
            manifest["object"] = object
            try JSONSerialization.data(withJSONObject: manifest).write(to: state, options: .atomic)
        }
        guard seen == revisions else { return false }
        if let archive { try? storage.retain(stage, entry: archive, origin: target) }
        guard try Data(contentsOf: lock(project)) == pins,
              try Data(contentsOf: lock(peer)) == pins else { return false }
        // An Xcode resolution that started during cloning always wins.
        if renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        throw Failure("Cannot install packages: " + String(cString: strerror(errno)))
    }

    private func git(_ checkout: URL, _ args: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-optional-locks", "-c", "core.fsmonitor=false"] + args
        process.currentDirectoryURL = checkout
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure("Couldn’t verify the cloned Git checkout.") }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}
