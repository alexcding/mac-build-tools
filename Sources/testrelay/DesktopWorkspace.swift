import AppKit
import Darwin
import Combine

/// The viewer owns a single disposable filesystem. Changing the app or
/// dismissing the sidebar must not discard files from an earlier step.
@MainActor
final class DesktopWorkspace: Identifiable, ObservableObject {
    let id = UUID()
    let workspace: Workspace
    let environment: [String: String]
    let console = Console()
    let probe = HostedProbe()
    let automation = PublishedFrames()
    let hasViewer: Bool
    private var record: URL?
    private var step: Process?
    @Published private(set) var activity: Activity
    private(set) var closed = false
    @Published var directory: URL
    @Published var selected: SessionFiles.Item?
    @Published var draft = ""

    func browse(_ url: URL, item: SessionFiles.Item? = nil) {
        directory = url
        selected = item
    }

    init(display: CGDirectDisplayID?, hasViewer: Bool) throws {
        let workspace = try Workspace()
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: workspace.project, withIntermediateDirectories: false)
            let template = Process()
            try workspace.configure(template, profile: DeveloperEnvironment())
            for name in ["Desktop", "Documents", "Downloads", ".Trash"] {
                try fm.createDirectory(at: workspace.root.appendingPathComponent("home/" + name),
                                       withIntermediateDirectories: false)
            }
            var env = template.environment ?? [:]
            env["TESTRELAY_DISPLAY_ID"] = display.map(String.init)
            env["TESTRELAY_PROJECT"] = workspace.project.path
            env["TESTRELAY_FRAME"] = nil
            if display == nil {
                let frame = workspace.root.appendingPathComponent("frame.png")
                env["TESTRELAY_FRAME"] = frame.path
                automation.watch(frame)
            }
            self.environment = env
            self.workspace = workspace
            self.hasViewer = hasViewer
            directory = workspace.project
            activity = Activity(kind: .desktop, workspace: workspace.project, hasViewer: hasViewer, project: "Virtual desktop")
            record = activity.publish()
        } catch {
            try? workspace.remove()
            throw error
        }
    }

    // Run the bundled hostless test, never an arbitrary UI-test runner.
    func runUnitTest(plugins: URL? = Bundle.main.builtInPlugInsURL) {
        guard !closed, !console.running, environment["TESTRELAY_FRAME"] != nil else { return }
        automation.reset()
        do {
            guard let plugins,
                  let bundle = Bundle(url: plugins.appendingPathComponent("ProbeFormTests.xctest")),
                  bundle.bundleIdentifier == "org.testrelay.probe.unit-tests",
                  let executable = bundle.executableURL,
                  FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw Failure("This test requires the packaged TestRelay app. Build it with Scripts/package.sh.")
            }
            let process = Process()
            // xcrun tries to update its global cache even under a temporary HOME.
            let run = #"developer=$(/usr/bin/xcode-select -p); exec "$developer/usr/bin/xctest" "$1""#
            try prepare(process, in: workspace.project, args: ["/bin/sh", "-ec", run, "unit-test", bundle.bundlePath])
            console.start(process, unitTest: true)
        } catch {
            console.unitTestFailedToStart(String(describing: error))
        }
    }

    func setProbePID(_ pid: pid_t?) {
        guard !closed else { return }
        activity.project = pid == nil ? "Virtual desktop" : "DesktopProbe"
        activity.childPID = pid
        record = activity.publish() ?? record
    }

    func updateApp(_ app: DesktopApp?, bundle: URL? = nil) {
        guard !closed else { return }
        activity.childPID = app?.process.processIdentifier
        activity.project = bundle?.deletingPathExtension().lastPathComponent ?? "Virtual desktop"
        record = activity.publish() ?? record
    }

    func prepare(_ process: Process, in folder: URL, args: [String]) throws {
        guard !closed else { throw Failure("This workspace has ended.") }
        try SessionFiles.checkDirectory(folder, root: workspace.root)
        process.currentDirectoryURL = folder
        var env = environment
        env["PWD"] = folder.path
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        filterWrites(process, in: workspace, args: args)
    }

    func shell(_ command: String, in folder: URL) throws -> Process {
        let process = Process()
        try prepare(process, in: folder, args: ["/bin/sh", "-c", command])
        return process
    }

    // The copy runs inside the same write filter as the app. A destination
    // that races with a symlink replacement cannot write through to the host.
    func importProcess(_ source: URL, in folder: URL) throws -> Process {
        let url = source.resolvingSymlinksInPath()
        let path = url.path
        let root = workspace.root.resolvingSymlinksInPath().path
        guard path != "/", path != FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path,
              path != root, !path.hasPrefix(root + "/"), !root.hasPrefix(path + "/") else {
            throw Failure("Choose a file or project folder outside this session.")
        }
        let process = Process()
        try prepare(process, in: folder, args: ["/bin/cp", "-cRPn", path, "."])
        var info = stat()
        guard lstat(folder.appendingPathComponent(url.lastPathComponent).path, &info) == -1, errno == ENOENT else {
            throw Failure("An item with that name already exists.")
        }
        return process
    }

    func runStep(_ command: String, timeout: Int, checkWindow: () throws -> Void = {}) async throws {
        let process = try shell(command, in: workspace.project)
        try launchCommand(process)
        step = process
        defer { step = nil; terminateGroup(process) }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeout))
        var nextCheck = ContinuousClock.now.advanced(by: .milliseconds(180))
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw Failure("Shell step timed out.") }
            if ContinuousClock.now >= nextCheck {
                try checkWindow()
                nextCheck = ContinuousClock.now.advanced(by: .milliseconds(180))
            }
            try await Task.sleep(until: min(deadline, .now.advanced(by: .milliseconds(50))), clock: .continuous)
        }
        try Task.checkCancellation()
        guard status(process) == 0 else { throw Failure("Shell step failed with exit \(status(process)).") }
    }

    func finish() {
        guard !closed else { return }
        closed = true
        probe.stop()
        automation.stop()
        console.shutdown()
        if let step { terminateGroup(step) }
        if let record { try? FileManager.default.removeItem(at: record) }
        do { try workspace.remove() } catch { report("Cleanup failed: \(error)") }
    }
}

enum SessionFiles {
    struct Item: Identifiable, Equatable, Sendable {
        enum Kind { case folder, file, link, other }
        let url: URL
        let kind: Kind
        let size: Int64
        var id: String { url.path }
        var name: String { url.lastPathComponent }
        var command: String? {
            let interpreters = ["sh": "sh", "bash": "bash", "zsh": "zsh", "py": "python3",
                                "js": "node", "mjs": "node", "rb": "ruby", "swift": "swift"]
            guard kind == .file, let interpreter = interpreters[url.pathExtension.lowercased()] else { return nil }
            return interpreter + " './" + name.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

    private static func descriptor(_ url: URL, root: URL, directory: Bool) throws -> Int32 {
        let path = url.path
        let components = path.split(separator: "/")
        guard url.isFileURL, (path == root.path || path.hasPrefix(root.path + "/")),
              !components.contains(".."), !components.contains("."), !path.utf8.contains(0) else {
            throw Failure("Choose a location in this session.")
        }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw Failure("Cannot open \(url.lastPathComponent). Links are not followed.") }
        return fd
    }

    private static func checkName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
            throw Failure("Choose a valid name without slashes.")
        }
    }

    // All mutations are relative to checked directory handles. Never follow
    // a replaced parent, overwrite another item or touch the login's Trash.
    static func newFolder(_ name: String, in folder: URL, root: URL) throws {
        try checkName(name)
        let fd = try descriptor(folder, root: root, directory: true)
        defer { close(fd) }
        guard mkdirat(fd, name, 0o700) == 0 else { throw systemFailure("Create folder") }
    }

    static func move(_ item: Item, to folder: URL, name: String, root: URL) throws {
        try checkName(name)
        try checkName(item.name)
        let from = try descriptor(item.url.deletingLastPathComponent(), root: root, directory: true)
        defer { close(from) }
        let to = try descriptor(folder, root: root, directory: true)
        defer { close(to) }
        guard renameatx_np(from, item.name, to, name, UInt32(RENAME_EXCL)) == 0 else {
            throw systemFailure("Move item")
        }
    }

    static func checkDirectory(_ url: URL, root: URL) throws {
        close(try descriptor(url, root: root, directory: true))
    }

    // Accept the short paths shown in the sidebar and the full paths printed by tools.
    static func location(_ path: String, in folder: URL, root: URL) throws -> URL {
        let path = path.hasPrefix(root.path + "/") ? String(path.dropFirst(root.path.count)) : path
        let base: URL
        let rest: Substring
        if path == "~" || path.hasPrefix("~/") {
            base = root.appendingPathComponent("home")
            rest = path.dropFirst()
        } else if path.hasPrefix("/") {
            base = root
            rest = path.dropFirst()
        } else {
            base = folder
            rest = path[...]
        }
        var url = base
        for part in rest.split(separator: "/") where part != "." {
            if part == ".." { throw Failure("Use a path without .. components.") }
            url.appendPathComponent(String(part), isDirectory: true)
        }
        let first = url.path.dropFirst(root.path.count + 1).split(separator: "/").first
        guard let first, ["home", "project", "tmp"].contains(String(first)) else {
            throw Failure("Choose a folder under /project, /home or /tmp.")
        }
        try checkDirectory(url, root: root)
        return url
    }

    static func contents(of folder: URL, root: URL) async throws -> [Item] {
        try list(folder, root: root)
    }

    static func list(_ folder: URL, root: URL) throws -> [Item] {
        let fd = try descriptor(folder, root: root, directory: true)
        guard let dir = fdopendir(fd) else { close(fd); throw systemFailure("Open folder") }
        defer { closedir(dir) }
        var items: [Item] = []
        while let entry = readdir(dir) {
            try Task.checkCancellation()
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind: Item.Kind
            switch info.st_mode & S_IFMT {
            case S_IFDIR: kind = .folder
            case S_IFREG: kind = .file
            case S_IFLNK: kind = .link
            default: kind = .other
            }
            items.append(Item(url: folder.appendingPathComponent(name, isDirectory: kind == .folder),
                              kind: kind, size: info.st_size))
        }
        return items.sorted {
            if ($0.kind == .folder) != ($1.kind == .folder) { return $0.kind == .folder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func preview(_ file: URL, root: URL) throws -> String {
        let fd = try descriptor(file, root: root, directory: false)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure("Preview requires a regular file.") }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 65536) ?? Data()
        guard !data.contains(0) else { return "Binary file · No text preview" }
        let text = String(decoding: data, as: UTF8.self)
        return (text.isEmpty ? "Empty file" : text) + (info.st_size > data.count ? "\n… Preview limited to 64 KB" : "")
    }
}
