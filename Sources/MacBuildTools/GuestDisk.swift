import Darwin
import Foundation

// A standalone Tart base or a compressed Mac Build Tools base. In particular,
// never import shares, network settings or startup commands from the base.
struct GuestDisk: Sendable {
    /// Where the person keeps VM images, by `mbt vm folder`. Nil until they choose, and while it is gone.
    static func library(chosen file: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MacBuildTools/vm-folder")) -> URL? {
        guard let path = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .newlines), path.hasPrefix("/") else { return nil }
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue ? URL(fileURLWithPath: path, isDirectory: true) : nil
    }

    struct Configuration: Decodable, Sendable {
        let version: Int
        let os: String?
        let arch: String?
        let hardwareModel: Data
        let ecid: Data
        let cpuCountMin: Int
        let memorySizeMin: UInt64

        var sessionCPUCount: Int { max(2, cpuCountMin) }
        var sessionMemory: UInt64 { max(4 << 30, memorySizeMin) }
    }

    struct Image: Identifiable, Equatable, Sendable {
        let id: URL
        let diskBytes: Int64
        let memory: UInt64
        let compressed: Bool
        let runtimeBytes: Int64
        var name: String { GuestDisk.name(of: id) }
    }

    private struct Receipt: Decodable {
        struct Runtime: Decodable { let version: Int, platform: String }
        let runtime: Runtime?
        let files: [String: String]
    }

    // A cold simulator boot needs memory in addition to the guest desktop.
    private static let simulatorMemory: UInt64 = 8 << 30

    static func name(of base: URL) -> String {
        (base.pathExtension == "nosync" ? base.deletingPathExtension() : base).lastPathComponent
    }

    // Read the small metadata files only. Reopen and validate the selected
    // image under the Tart lock when starting, since the folder can change.
    static func images(in library: URL) throws -> [Image] {
        let entries = try FileManager.default.contentsOfDirectory(at: library,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        return entries.compactMap { entry -> Image? in
            guard let flags = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  flags.isDirectory == true, flags.isSymbolicLink == false else { return nil }
            return try? withBase(entry) { model, disk, _, compressed, layer in
                var info = stat()
                guard fstat(disk.fileDescriptor, &info) == 0 else { throw Failure("Cannot inspect the disk image.") }
                let bytes = info.st_blocks * 512
                if let layer, fstat(layer.fileDescriptor, &info) != 0 { throw Failure("Cannot inspect the simulator layer.") }
                return Image(id: entry, diskBytes: bytes,
                             memory: max(model.sessionMemory, layer == nil ? 0 : simulatorMemory),
                             compressed: compressed, runtimeBytes: layer == nil ? 0 : info.st_blocks * 512)
            }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    let config: Configuration
    let root: URL
    let compressed: Bool
    let hasRuntime: Bool
    var memory: UInt64 { max(config.sessionMemory, hasRuntime ? Self.simulatorMemory : 0) }
    var cpus: Int { max(config.sessionCPUCount, hasRuntime ? 4 : 2) }
    var readOnlyBase: URL { root.appendingPathComponent("base/disk.img") }
    var disk: URL { root.appendingPathComponent("disk.img") }
    var nvram: URL { root.appendingPathComponent("nvram.bin") }
    var savedState: URL { root.appendingPathComponent("state.vzvmsave") }

    private static func withBase<Result>(_ base: URL,
        _ read: (Configuration, FileHandle, FileHandle, Bool, FileHandle?) throws -> Result) throws -> Result {
        guard base.isFileURL else { throw Failure("Choose a local macOS VM folder.") }
        let directory = open(base.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure("Cannot open the selected VM folder.") }
        defer { close(directory) }

        func file(_ name: String) throws -> FileHandle {
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Failure("Expected \(name) in a standalone Tart VM folder.") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
                throw Failure("Expected a regular file for \(name).")
            }
            return handle
        }

        guard faccessat(directory, "config.json", F_OK, 0) == 0 else {
            throw Failure("Choose a VM folder containing config.json, nvram.bin and either disk.img or disk.dmg.")
        }
        let metadata = try file("config.json")
        // Tart takes a POSIX write lock on this file while its VM is running.
        // Keep our read lock until both clones are complete.
        defer { try? metadata.close() }
        var lock = flock()
        lock.l_type = Int16(F_RDLCK)
        lock.l_whence = Int16(SEEK_SET)
        guard fcntl(metadata.fileDescriptor, F_SETLK, &lock) == 0 else {
            throw Failure("Shut down the base Mac before starting an isolated session.")
        }
        for name in ["state.vzvmsave", "overlay.asif"] {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw Failure("Choose a shut-down, standalone Mac. Suspended or layered VMs are unsupported.")
            }
        }
        guard let data = try metadata.read(upToCount: 65537), data.count <= 65536,
              let model = try? JSONDecoder().decode(Configuration.self, from: data),
              model.version == 1, (model.os ?? "darwin") == "darwin", (model.arch ?? "arm64") == "arm64",
              !model.hardwareModel.isEmpty, !model.ecid.isEmpty,
              model.cpuCountMin > 0, model.memorySizeMin > 0 else {
            throw Failure("Choose a local Apple silicon macOS base with a valid Tart configuration.")
        }
        func present(_ name: String) throws -> Bool {
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
            guard errno == ENOENT else { throw Failure("Cannot inspect \(name).") }
            return false
        }
        let compressed = try present("disk.dmg")
        guard try present("disk.img") != compressed else {
            throw Failure("Choose a base with exactly one disk image.")
        }
        var layer: FileHandle?
        if try present("local-checksums.json") {
            let receipt = try file("local-checksums.json")
            guard let bytes = try receipt.read(upToCount: 16385), bytes.count <= 16384,
                  let record = try? JSONDecoder().decode(Receipt.self, from: bytes),
                  (record.runtime != nil) == (record.files["runtime.asif"] != nil) else {
                throw Failure("Invalid local template receipt.")
            }
            if let runtime = record.runtime {
                let handle = try file("runtime.asif")
                var info = stat()
                guard compressed, runtime.version == 1,
                      ["iOS", "tvOS", "watchOS", "visionOS"].contains(runtime.platform),
                      fstat(handle.fileDescriptor, &info) == 0, info.st_mode & 0o222 == 0,
                      try handle.read(upToCount: 4) == Data("shdw".utf8) else {
                    throw Failure("Expected a read-only simulator layer for this base.")
                }
                layer = handle
            }
        }
        guard try present("runtime.asif") == (layer != nil) else {
            throw Failure("Incomplete simulator template.")
        }
        return try read(model, file(compressed ? "disk.dmg" : "disk.img"), file("nvram.bin"), compressed, layer)
    }

    init(base: URL) throws {
        (config, root, compressed, hasRuntime) = try Self.withBase(base) { model, disk, nvram, compressed, layer in
            let root = try Workspace().root // Empty 0700 directory. Never snapshot the host project or home.
            do {
                var files = [(compressed ? "disk.dmg" : "disk.img", disk), ("nvram.bin", nvram)]
                if let layer { files.append(("disk.img", layer)) }
                for (name, source) in files {
                    let target = root.appendingPathComponent(name)
                    guard fclonefileat(source.fileDescriptor, AT_FDCWD, target.path, 0) == 0 else {
                        throw Failure("Cannot clone \(name). Use the same APFS volume as the temporary folder.")
                    }
                    guard chmod(target.path, name == "disk.dmg" ? 0o400 : 0o600) == 0 else {
                        throw Failure("Cannot prepare private VM storage.")
                    }
                }
                return (model, root, compressed, layer != nil)
            } catch {
                try FileManager.default.removeItem(at: root)
                throw error
            }
        }
        if compressed {
            do {
                guard #available(macOS 27, *) else { throw Failure("Compressed bases require macOS 27 or later.") }
                try CompressedVolume(root: root).attach()
            } catch {
                try remove()
                throw error
            }
        }
    }

    func remove() throws {
        if compressed { try CompressedVolume(root: root).detach() }
        try FileManager.default.removeItem(at: root)
    }
}
