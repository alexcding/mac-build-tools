import Darwin
import SwiftUI

enum SessionUsage {
    static func footprint(_ pid: pid_t) -> Int64? {
        usage(pid).flatMap { Int64(exactly: $0.ri_phys_footprint) }
    }

    private static func usage(_ pid: pid_t) -> rusage_info_v2? {
        guard pid > 1 else { return nil }
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return result == 0 ? info : nil
    }

    // Each viewer has one private disk. The VM service is launched by
    // launchd, so process ancestry and the number of running VMs are
    // insufficient to attribute memory. Resolve the disk owner once per
    // boot and check its start time on every sample to reject PID reuse.
    struct GuestProcess: Sendable {
        private let pid: pid_t
        private let started: UInt64

        init?(disk: URL) {
            var pids = [pid_t](repeating: 0, count: 16)
            let bytes = pids.withUnsafeMutableBytes { buffer in
                proc_listpidspath(UInt32(PROC_UID_ONLY), getuid(), disk.path,
                                  UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY), buffer.baseAddress, Int32(buffer.count))
            }
            guard bytes > 0, bytes < pids.count * MemoryLayout<pid_t>.stride else { return nil }
            let owners = pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).filter { pid in
                var path = [UInt8](repeating: 0, count: 4096)
                let count = proc_pidpath(pid, &path, UInt32(path.count))
                guard count > 0 else { return false }
                let executable = String(decoding: path.prefix(Int(count)), as: UTF8.self)
                return executable.hasPrefix("/System/Library/Frameworks/Virtualization.framework/") &&
                    executable.hasSuffix("/com.apple.Virtualization.VirtualMachine")
            }
            guard owners.count == 1, let owner = owners.first, let info = usage(owner) else { return nil }
            pid = owner
            started = info.ri_proc_start_abstime
        }

        var hostBytes: Int64? {
            guard let info = usage(pid), info.ri_proc_start_abstime == started,
                  let vm = Int64(exactly: info.ri_phys_footprint),
                  let viewer = footprint(getpid()) else { return nil }
            return vm + viewer
        }
    }

    struct Storage: Equatable, Sendable {
        var privateBytes: Int64 = 0
        var logicalBytes: Int64 = 0
    }

    // getattrlist returns the byte length, the requested attribute bitmap,
    // then an off_t for ATTR_CMNEXT_PRIVATESIZE. Shared clone blocks are free
    // to this workspace until a write gives it a private copy.
    private struct FileAllocation {
        var length: UInt32 = 0
        var returned = attribute_set_t()
        var bytes: off_t = 0
    }

    static func storage(in root: URL) -> Storage? {
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else { return nil }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr = UInt32(ATTR_CMNEXT_PRIVATESIZE)
        let flags = UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)
        var incomplete = false
        guard let contents = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [],
            errorHandler: { _, error in
                if (error as NSError).code == NSFileReadNoSuchFileError { return true }
                incomplete = true
                return false
            }) else { return nil }
        var result = Storage()
        var linked: Set<ino_t> = []
        for case let url as URL in contents {
            if Task.isCancelled { return nil }
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { continue }
                return nil
            }
            if info.st_dev != rootInfo.st_dev { contents.skipDescendants(); continue }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            if info.st_nlink > 1 && !linked.insert(info.st_ino).inserted { continue }
            var allocation = FileAllocation()
            guard getattrlist(url.path, &request, &allocation, MemoryLayout<FileAllocation>.size, flags) == 0 else {
                if errno == ENOENT { continue }
                return nil
            }
            guard allocation.returned.forkattr & request.forkattr != 0, allocation.bytes >= 0 else { return nil }
            result.privateBytes += allocation.bytes
            result.logicalBytes += info.st_size
        }
        return incomplete ? nil : result
    }

    // Only scan a workspace created under this user's Mac Build Tools temp root.
    static func workspaceRoot(for project: URL) -> URL? {
        let root = project.deletingLastPathComponent()
        let name = root.lastPathComponent
        guard project.isFileURL, project.lastPathComponent == "project",
              name.hasPrefix("macbuildtools-"),
              UUID(uuidString: String(name.dropFirst("macbuildtools-".count))) != nil,
              root.deletingLastPathComponent().resolvingSymlinksInPath().path ==
                FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path else { return nil }
        return root
    }

    static func measureStorage(for project: URL) async -> Storage? {
        guard let root = workspaceRoot(for: project) else { return nil }
        return storage(in: root)
    }
}

struct UsageLabels: View {
    let job: Activity
    var compact = false
    @State private var owner: Int64?
    @State private var child: Int64?
    @State private var disk: SessionUsage.Storage?

    private static func bytes(_ count: Int64?) -> String {
        guard let count else { return "—" }
        return count == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private var memory: Int64? {
        guard let owner else { return nil }
        guard job.childPID != nil else { return owner }
        guard let child else { return nil }
        return owner + child
    }

    var body: some View {
        HStack(spacing: compact ? 10 : 16) {
            metric("Memory", icon: "memorychip", count: memory)
                .help("Mac Build Tools \(Self.bytes(owner)) + direct child \(Self.bytes(child)). Excludes other processes.")
            metric("Storage", icon: "internaldrive", count: disk?.privateBytes)
                .help("Private workspace storage. Files total \(Self.bytes(disk?.logicalBytes)) including shared APFS data.")
        }
        .font(compact ? .caption : .callout)
        .monospacedDigit()
        .fixedSize()
        .task(id: job.childPID) {
            while !Task.isCancelled {
                owner = SessionUsage.footprint(job.pid)
                child = job.childPID.flatMap(SessionUsage.footprint)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: job.id, priority: .utility) {
            guard let project = job.workspace else { return }
            while !Task.isCancelled {
                let result = await SessionUsage.measureStorage(for: project)
                guard !Task.isCancelled else { return }
                disk = result
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func metric(_ label: String, icon: String, count: Int64?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(.secondary)
            if !compact { Text(label).foregroundStyle(.secondary) }
            Text(Self.bytes(count)).fontWeight(.medium)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(count == nil ? "Unavailable" : Self.bytes(count))
    }
}
