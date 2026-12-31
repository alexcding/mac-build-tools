import Darwin
import Foundation

// Only the submitting login publishes a job. CLI, MCP and app launches all
// go through these same two paths. The metadata excludes arguments and preview pixels.
struct Activity: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let pid: pid_t
    var childPID: pid_t?
    var suspended: Bool?
    let hasViewer: Bool?
    let started: Date
    var project: String
    let kind: Kind
    let worker: String?
    let workspace: URL?

    enum Kind: String, Codable {
        case offscreen = "Offscreen view", command = "Command", mac = "macOS", ios = "iOS Simulator", desktop = "Desktop"

        case guest = "Isolated Mac"

        var icon: String {
            switch self {
            case .command: "terminal"
            case .offscreen: "cursorarrow.click"
            case .mac: "macwindow"
            case .ios: "iphone"
            case .desktop: "desktopcomputer"
            case .guest: "lock"
            }
        }
    }

    init(id: UUID = UUID(), kind: Kind, worker: String? = nil, workspace: URL? = nil,
         childPID: pid_t? = nil, hasViewer: Bool = false,
         project: String = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).lastPathComponent) {
        self.id = id
        self.pid = getpid()
        self.childPID = childPID
        self.hasViewer = hasViewer ? true : nil
        self.started = Date()
        self.project = project
        self.kind = kind
        self.worker = worker
        self.workspace = workspace
    }

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.alexcding.macbuildtools/Active", isDirectory: true)
    }

    func publish(in directory: URL = Self.directory) -> URL? {
        let file = directory.appendingPathComponent(id.uuidString + ".json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(self).write(to: file, options: .atomic)
            return file
        } catch {
            report("Could not publish menu status: \(error.localizedDescription)")
            return nil
        }
    }

    static func current(in directory: URL = Self.directory) -> [Self] {
        let files = FileManager.default
        let urls = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> Self? in
            guard url.pathExtension == "json", let data = try? Data(contentsOf: url),
                  let job = try? JSONDecoder().decode(Self.self, from: data),
                  job.id.uuidString == url.deletingPathExtension().lastPathComponent,
                  job.pid > 1 else { return nil }
            guard kill(job.pid, 0) == 0 else {
                if errno == ESRCH { try? files.removeItem(at: url) }
                return nil
            }
            return job
        }.sorted { $0.started < $1.started }
    }

    var previewPath: String { Self.previewPath(id) }
    static func previewPath(_ id: UUID) -> String { "/private/tmp/macbuildtools-preview-\(id.uuidString).sock" }
}
