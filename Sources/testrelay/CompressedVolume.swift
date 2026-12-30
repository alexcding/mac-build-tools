import Darwin
import Foundation

/// The compressed disk is a single read-only APFS volume holding disk.img.
/// It is mounted inside a 0700 session directory. Only the ASIF file reaches
/// Virtualization, never a host filesystem or a mount inside the guest.
struct CompressedVolume {
    let root: URL
    private var volume: URL { root.appendingPathComponent("base", isDirectory: true) }
    private var archive: URL { root.appendingPathComponent("disk.dmg") }

    @discardableResult
    private func diskutil(_ arguments: [String]) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure("Disk Utility couldn’t \(arguments.last == volume.path ? "eject" : "open") the compressed VM at \(root.path).")
        }
        return output
    }

    private func properties(_ arguments: [String]) throws -> [String: Any] {
        let data = try diskutil(arguments)
        guard let value = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Failure("Unable to inspect the compressed VM.")
        }
        return value
    }

    func attach() throws {
        let info = try properties(["image", "info", "--plist", archive.path])
        guard let format = info["Image Format"] as? String, ["ULFO", "ULMO"].contains(format),
              let partitions = info["Partitions"] as? [[String: Any]],
              partitions.compactMap({ $0["content-hint"] as? String }) == [
                "GUID_partition_scheme", "Apple_APFS", "Apple_APFS_Container", "Apple_APFS_Volume"
              ] else { throw Failure("Choose a Mac Build Tools compressed base with one APFS volume.") }

        let result = try properties(["image", "attach", "--plist", "--readOnly", "--nobrowse",
                                     "--mountOptions", "nodev,nosuid,noexec", "--mountPoint", volume.path, archive.path])
        var file = stat()
        var fs = statfs()
        let required = UInt32(MNT_RDONLY | MNT_NODEV | MNT_NOSUID | MNT_NOEXEC | MNT_DONTBROWSE)
        guard let devices = result["system-entities"] as? [[String: Any]],
              devices.compactMap({ $0["mount-point"] as? String }) == [volume.path],
              try mounted(), statfs(volume.path, &fs) == 0, fs.f_flags & required == required,
              lstat(volume.appendingPathComponent("disk.img").path, &file) == 0,
              file.st_mode & S_IFMT == S_IFREG, file.st_size > 0 else {
            throw Failure("The compressed VM must contain one read-only disk.img.")
        }
    }

    private func mounted() throws -> Bool {
        var mount = stat()
        guard lstat(volume.path, &mount) == 0 else {
            if errno == ENOENT { return false }
            throw Failure("Cannot inspect the private mount point.")
        }
        var parent = stat()
        guard mount.st_mode & S_IFMT == S_IFDIR, lstat(root.path, &parent) == 0 else {
            throw Failure("Unexpected private mount point.")
        }
        return mount.st_dev != parent.st_dev
    }

    func detach() throws {
        // Never ask Disk Utility to eject the host's filesystem. Never
        // recursively remove a session with a volume still mounted in it.
        guard try mounted() else { return }
        try diskutil(["eject", volume.path])
        if try mounted() { throw Failure("The session volume is still mounted at \(volume.path).") }
    }
}
