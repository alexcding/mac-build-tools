// Run through vm_probe.py --measure on Apple silicon with macOS 27 or later.
// This intentionally has no guest OS, network device, shared folders or viewer.
import DiskImageKit
import Foundation
import Virtualization

struct ProbeError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@main @MainActor
struct VMOverhead {
    static let base = URL(filePath: "base.asif")

    static func allocation(_ url: URL) throws -> Int64 {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw ProbeError("Missing \(url.lastPathComponent)") }
        return info.st_blocks * 512
    }

    static func machine(_ name: String, _ requirements: VZMacOSConfigurationRequirements) throws -> VZVirtualMachine {
        let config = VZVirtualMachineConfiguration()
        let platform = VZMacPlatformConfiguration()
        let auxiliary = URL(filePath: name + ".aux")
        platform.hardwareModel = requirements.hardwareModel
        platform.machineIdentifier = VZMacMachineIdentifier()
        platform.auxiliaryStorage = try VZMacAuxiliaryStorage(
            creatingStorageAt: auxiliary, hardwareModel: requirements.hardwareModel)
        config.platform = platform
        config.bootLoader = VZMacOSBootLoader()
        config.cpuCount = requirements.minimumSupportedCPUCount
        config.memorySize = requirements.minimumSupportedMemorySize

        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [VZMacGraphicsDisplayConfiguration(
            widthInPixels: 1024, heightInPixels: 768, pixelsPerInch: 80)]
        config.graphicsDevices = [graphics]
        config.keyboards = [VZMacKeyboardConfiguration()]
        config.pointingDevices = [VZMacTrackpadConfiguration()]

        let overlay = URL(filePath: name + ".asif")
        let disk = try DiskImage(opening: .open(url: base, mode: .readOnly))
        let stack = try disk.appending(.asifLayer(url: overlay, type: .overlay))
        guard stack.layers.map(\.openMode) == [.readOnly, .readWrite] else {
            throw ProbeError("Unexpected disk layer permissions.")
        }
        let attachment = try VZDiskImageStorageDeviceAttachment(diskImage: stack)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]
        try config.validate()
        print("\(name) fresh overlay \(try allocation(overlay) / 1024) KiB, auxiliary \(try allocation(auxiliary) / 1024) KiB")
        return VZVirtualMachine(configuration: config)
    }

    // The public API has no per-machine process ID. Sample only new VM
    // helpers and skip the reading if their number does not match the run.
    static func helperPIDs() throws -> Set<pid_t> {
        let ps = Process()
        let pipe = Pipe()
        ps.executableURL = URL(filePath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,comm="]
        ps.standardOutput = pipe
        try ps.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        guard ps.terminationStatus == 0 else { throw ProbeError("Failed to list VM helpers.") }
        return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
            guard line.hasSuffix("/com.apple.Virtualization.VirtualMachine"),
                  let value = line.split(separator: " ").first else { return nil }
            return pid_t(value)
        })
    }

    static func footprint(_ pid: pid_t) -> UInt64? {
        var usage = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return status == 0 ? usage.ri_phys_footprint : nil
    }

    static func run(_ machines: [VZVirtualMachine], baseline: Set<pid_t>) async throws {
        func sample(_ label: String) async throws {
            try await Task.sleep(for: .milliseconds(800))
            let current = try helperPIDs()
            let readings = current.subtracting(baseline).compactMap(footprint)
            guard baseline.isSubset(of: current), current.count == baseline.count + machines.count,
                  readings.count == machines.count else {
                print("\(label) VM helper attribution unavailable")
                return
            }
            let total = Double(readings.reduce(0, +)) / 1_048_576
            print("\(label) \(machines.count) VM helper(s), \(String(format: "%.1f", total)) MiB combined")
        }

        do {
            for vm in machines { try await vm.start() }
            try await sample("Running")
            for vm in machines { try await vm.pause() }
            try await sample("Paused")
            for vm in machines { try await vm.stop() }
        } catch {
            for vm in machines where vm.canStop { try? await vm.stop() }
            throw error
        }
    }

    static func main() async {
        do {
            guard VZVirtualMachine.isSupported else { throw ProbeError("Virtualization unavailable.") }
            let image = try await VZMacOSRestoreImage.latestSupported
            guard let requirements = image.mostFeaturefulSupportedConfiguration else {
                throw ProbeError("No supported Mac hardware model.")
            }
            print("Blank hardware only. Guest macOS, Xcode and Simulator memory are excluded.")
            print("macOS \(image.operatingSystemVersion.majorVersion) guest minimum \(requirements.minimumSupportedMemorySize / 1_048_576) MiB each")
            try autoreleasepool {
                _ = try DiskImage(creating: .asif(url: base, blockCount: 64 * 1024 * 1024 * 1024 / 512, blockSize: .bytes512))
            }
            print("Empty shared disk 64 GiB capacity, \(try allocation(base) / 1024) KiB allocated")
            let baseline = try helperPIDs()
            if CommandLine.arguments.contains("--low-memory") {
                for name in ["A", "B"] {
                    try await run([machine(name, requirements)], baseline: baseline)
                }
            } else {
                try await run([machine("A", requirements), machine("B", requirements)], baseline: baseline)
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
