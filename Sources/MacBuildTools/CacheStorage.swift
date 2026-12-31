import CryptoKit
import Darwin
import Foundation

/// Only completed, content-keyed snapshots belong to the eviction policy.
/// Each entry records its logical length once, keeping UI refreshes independent of package count.
struct CacheStorage: Sendable {
    static let standard = CacheStorage(root: BuildCache.physical(FileManager.default.homeDirectoryForCurrentUser)
        .appendingPathComponent("Library/Caches/com.alexcding.macbuildtools/BuildCache-v1"))
    let root: URL
    var limit: Int64 = 5 * 1024 * 1024 * 1024
    private var fm: FileManager { .default }

    struct Snapshot: Codable, Sendable {
        let origin: String
        let bytes: Int64
        let created: Date
    }

    struct Report: Codable, Sendable {
        let hits: Int
        let misses: Int
        let mapped: Bool
    }

    struct Usage: Sendable {
        var bytes: Int64 = 0
        var snapshots = 0
        var report: Report?
        var prepared = 0
    }

    var reportFile: URL { root.appendingPathComponent("compiler.json") }

    func entry(project: URL, pins: Data, toolchain: Data) -> URL {
        var hash = SHA256()
        for field in [Data(project.path.utf8), pins, toolchain] {
            hash.update(data: field)
            hash.update(data: [0])
        }
        return root.appendingPathComponent(hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private func ensureRoot() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard BuildCache.physical(root).path == root.path else { throw Failure("Unexpected cache directory link.") }
    }

    func snapshot(_ entry: URL) -> Snapshot? {
        guard BuildCache.physical(entry).path == entry.path,
              let data = try? Data(contentsOf: entry.appendingPathComponent("snapshot.json")),
              let info = try? JSONDecoder().decode(Snapshot.self, from: data),
              info.bytes >= 0, info.bytes <= 5 * 1024 * 1024 * 1024, info.origin.hasSuffix("/SourcePackages") else { return nil }
        return info
    }

    private func entries() throws -> [(URL, Snapshot)] {
        guard fm.fileExists(atPath: root.path) else { return [] }
        try ensureRoot()
        return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).compactMap { url in
            let name = url.lastPathComponent
            guard name.count == 64, name.allSatisfy(\.isHexDigit), let info = snapshot(url) else { return nil }
            return (url, info)
        }
    }

    func usage() throws -> Usage {
        let saved = try entries()
        let report = try? JSONDecoder().decode(Report.self, from: Data(contentsOf: reportFile))
        return Usage(bytes: saved.reduce(0) { $0 + $1.1.bytes }, snapshots: saved.count, report: report,
                     prepared: (try? fm.attributesOfItem(atPath: preparedFile.path)[.size] as? Int) ?? 0)
    }

    private var preparedFile: URL { root.appendingPathComponent("prepared") }

    /// One byte for each prepared worktree. Appending keeps the count right when the app and `mbt` run together.
    func countPrepared() {
        guard (try? ensureRoot()) != nil else { return }
        let fd = open(preparedFile.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        _ = write(fd, "1", 1)
        close(fd)
    }

    func record(_ report: Report) throws {
        try ensureRoot()
        try JSONEncoder().encode(report).write(to: reportFile, options: .atomic)
    }

    private func prune(clear: Bool) throws {
        let saved = try entries().sorted { $0.1.created < $1.1.created }
        var bytes = saved.reduce(0) { $0 + $1.1.bytes }
        for (url, info) in saved where clear || bytes > limit {
            do { try fm.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { }
            bytes -= info.bytes
        }
    }

    func clear() throws { try prune(clear: true) }

    func retain(_ stage: URL, entry: URL, origin: URL) throws {
        try ensureRoot()
        let temp = root.appendingPathComponent(".staging-" + UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        let copy = temp.appendingPathComponent("SourcePackages")
        guard clonefile(stage.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
            throw Failure("Snapshots need an APFS volume shared with Derived Data.")
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        var readError: Error?
        guard let files = fm.enumerator(at: copy, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
            readError = error
            return false
        }) else { throw Failure("Cannot inspect package snapshot.") }
        var size: Int64 = 0
        for case let url as URL in files {
            let values = try url.resourceValues(forKeys: keys)
            if values.isRegularFile == true { size += Int64(values.fileSize ?? 0) }
            if size > limit { return }
        }
        if let readError { throw readError }
        let info = Snapshot(origin: origin.path, bytes: size, created: Date())
        try JSONEncoder().encode(info).write(to: temp.appendingPathComponent("snapshot.json"))
        if renamex_np(temp.path, entry.path, UInt32(RENAME_EXCL)) != 0 && errno != EEXIST {
            throw Failure("Could not save package snapshot.")
        }
        try prune(clear: false)
    }
}
