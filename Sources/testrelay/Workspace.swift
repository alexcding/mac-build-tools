import Darwin
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Workspace {
    let preparation = Progress(totalUnitCount: -1)
    private let files = FileManager.default
    let root: URL
    var project: URL { root.appendingPathComponent("project") }
    private var home: URL { root.appendingPathComponent("home") }
    private var tmp: URL { root.appendingPathComponent("tmp") }

    init() throws {
        guard let directory = realpath(files.temporaryDirectory.path, nil) else {
            throw Failure("Cannot resolve the temporary directory.")
        }
        defer { free(directory) }
        root = URL(fileURLWithPath: String(cString: directory))
            .appendingPathComponent("testrelay-" + UUID().uuidString)
        guard mkdir(root.path, 0o700) == 0 else {
            throw Failure("Cannot create \(root.path): \(String(cString: strerror(errno)))")
        }
    }

    static func withTemporaryRoot<T>(_ body: (Workspace) throws -> T) throws -> T {
        let workspace = try Workspace()
        let result: T
        do {
            result = try body(workspace)
        } catch {
            do { try workspace.remove() } catch { report("Cleanup failed: \(error)") }
            throw error
        }
        try workspace.remove()
        return result
    }

    func remove() throws {
        do { try files.removeItem(at: root) }
        catch { throw Failure("Could not remove \(root.path): \(error.localizedDescription)") }
    }

    func snapshot() throws {
        let source = URL(fileURLWithPath: files.currentDirectoryPath).resolvingSymlinksInPath()
        guard source.path != "/", source.path != files.homeDirectoryForCurrentUser.path else {
            throw Failure("Choose a project folder instead of the system or home directory.")
        }
        var relationship = FileManager.URLRelationship.other
        try files.getRelationship(&relationship, ofDirectoryAt: source, toItemAt: root)
        guard relationship == .other else {
            throw Failure("Choose a project directory outside the temporary folder's ancestors.")
        }
        try cloneDirectory(source, to: project)
    }

    func configure(_ child: Process, profile: DeveloperEnvironment? = nil, extra: [String] = []) throws {
        for folder in [home, tmp] {
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
        }

        child.currentDirectoryURL = project
        var env = ProcessInfo.processInfo.environment
        for key in ["OLDPWD", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"] {
            env.removeValue(forKey: key)
        }
        env["PWD"] = project.path
        env["HOME"] = home.path
        env["TMPDIR"] = tmp.path + "/"
        env["XDG_CACHE_HOME"] = home.appendingPathComponent(".cache").path
        env["CLANG_MODULE_CACHE_PATH"] = tmp.appendingPathComponent("ModuleCache").path
        env["SWIFT_MODULECACHE_PATH"] = tmp.appendingPathComponent("ModuleCache").path
        env["TESTRELAY_ROOT"] = root.path
        try profile?.prepare(home: home, extra: extra, environment: &env)
        child.environment = env
    }

    private func cloneDirectory(_ source: URL, to destination: URL) throws {
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        for name in try files.contentsOfDirectory(atPath: source.path) {
            if preparation.isCancelled { throw Failure("Interrupted while cloning.") }
            // A worktree's .git file can point straight back to the original repository.
            if [".git", ".build", "DerivedData"].contains(name) { continue }
            let entry = source.appendingPathComponent(name)
            let copy = destination.appendingPathComponent(name)
            let attributes = try files.attributesOfItem(atPath: entry.path)
            switch attributes[.type] as? FileAttributeType {
            case .typeDirectory:
                try cloneDirectory(entry, to: copy)
            case .typeRegular:
                guard clonefile(entry.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
                    throw Failure("Cannot clone \(entry.path): \(String(cString: strerror(errno)))")
                }
            case .typeSymbolicLink:
                let target = try files.destinationOfSymbolicLink(atPath: entry.path)
                guard !target.hasPrefix("/"), !target.split(separator: "/").contains("..") else {
                    throw Failure("Refusing absolute or parent-relative symlink at \(entry.path)")
                }
                try files.createSymbolicLink(atPath: copy.path, withDestinationPath: target)
            default:
                throw Failure("Unsupported file type at \(entry.path)")
            }
        }
    }
}
