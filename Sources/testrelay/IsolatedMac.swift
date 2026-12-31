import Foundation
import Security
import Virtualization
#if canImport(DiskImageKit)
import DiskImageKit
#endif

// The VM and its delegate both run on the main queue. Only a private clone
// can supply a block device. There is no host display or simulator provider.
@MainActor
final class IsolatedMac: NSObject, ObservableObject, @preconcurrency VZVirtualMachineDelegate {
    @Published private(set) var machine: VZVirtualMachine?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var library: URL?
    @Published private(set) var images: [GuestDisk.Image] = []
    private(set) var disk: GuestDisk?
    private(set) var base: URL?
    /// One screen for as long as the VM runs. A new one stays black until the guest draws again.
    private(set) var screen: VZVirtualMachineView?
    /// Holds the slot tests use, so only one VM runs at a time.
    private let exclusive: Bool
    private var slot: FileHandle?
    static let deleted = "Session deleted."

    init(exclusive: Bool = false) {
        self.exclusive = exclusive
        super.init()
    }

    /// The same lock as vm_slot in vm_probe.py. Nil while a test has it.
    static func takeSlot(in folder: URL = Activity.directory.deletingLastPathComponent()) -> FileHandle? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = open(folder.appendingPathComponent("vm-probe.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return flock(fd, LOCK_EX | LOCK_NB) == 0 ? handle : nil
    }

    private(set) var memorySize: UInt64 = 0
    private(set) var supportsSuspend = false
    private(set) var activity: Activity?
    private var card: URL?
    private var startup: Task<Void, Never>?
    private var shutdown: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var scanning: Task<Void, Never>?
    @Published private var transfer: Task<Void, Never>?

    var transferring: Bool { transfer != nil }
    var suspended: Bool { activity?.suspended == true }

    func prepareLibrary(in documents: URL = .documentsDirectory) {
        do {
            library = try GuestDisk.library(in: documents)
            refreshLibrary()
        } catch {
            message = "Couldn’t create TestRelay/VMs in Documents. Check folder access or choose a different VM folder."
        }
    }

    func refreshLibrary() {
        guard let library, !busy, scanning == nil else { return }
        scanning = Task {
            defer { scanning = nil }
            do {
                images = try await Task.detached(priority: .utility) { try GuestDisk.images(in: library) }.value
            } catch {
                images = []
                if !busy { message = "Cannot read the image library. Choose a VM folder directly." }
            }
        }
    }

    #if arch(arm64)
    nonisolated static func storage(for disk: GuestDisk) throws -> VZDiskImageStorageDeviceAttachment {
        if !disk.compressed {
            return try VZDiskImageStorageDeviceAttachment(url: disk.disk, readOnly: false)
        }
        #if canImport(DiskImageKit)
        if #available(macOS 27, *) {
            let source = try DiskImage(opening: .open(url: disk.readOnlyBase, mode: .readOnly))
            guard source.format == .asif else { throw Failure("The compressed VM needs an ASIF base disk.") }
            let stack: any StackedImage
            if FileManager.default.fileExists(atPath: disk.disk.path) {
                // Resume the same overlay, including all prior session writes.
                let layer = try DiskImage(opening: .open(url: disk.disk, mode: .readWrite))
                stack = try source.appending(layer)
            } else {
                stack = try source.appending(.asifLayer(url: disk.disk, type: .overlay))
            }
            return try VZDiskImageStorageDeviceAttachment(diskImage: stack)
        }
        #endif
        throw Failure("Compressed bases require macOS 27 and a Mac Build Tools build with DiskImageKit.")
    }

    static func configuration(for disk: GuestDisk) throws -> VZVirtualMachineConfiguration {
        let base = disk.config
        guard let hardware = VZMacHardwareModel(dataRepresentation: base.hardwareModel), hardware.isSupported,
              let identifier = VZMacMachineIdentifier(dataRepresentation: base.ecid) else {
            throw Failure("This guest's virtual hardware is incompatible with this Mac.")
        }
        guard disk.cpus <= VZVirtualMachineConfiguration.maximumAllowedCPUCount,
              disk.memory <= VZVirtualMachineConfiguration.maximumAllowedMemorySize else {
            throw Failure("This Mac does not have enough resources for the guest.")
        }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = hardware
        platform.machineIdentifier = identifier
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: disk.nvram)

        let configuration = VZVirtualMachineConfiguration()
        configuration.platform = platform
        configuration.bootLoader = VZMacOSBootLoader()
        configuration.cpuCount = disk.cpus
        configuration.memorySize = disk.memory
        let attachment = try storage(for: disk)
        configuration.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: 1440, heightInPixels: 900, pixelsPerInch: 80)]
        configuration.graphicsDevices = [graphics]
        configuration.keyboards = [VZMacKeyboardConfiguration()]
        configuration.pointingDevices = [VZMacTrackpadConfiguration()]
        // Deliberately omit network, shares, clipboard, sockets and passthrough.
        try configuration.validate()
        return configuration
    }
    #endif

    func start(base: URL) {
        guard !busy, shutdown == nil else { return }
        #if arch(arm64)
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.security.virtualization" as CFString, nil) as? Bool == true,
              VZVirtualMachine.isSupported else {
            message = "Virtualization is unavailable. Use the signed Mac Build Tools app on Apple silicon."
            return
        }
        if exclusive {
            slot = Self.takeSlot()
            guard slot != nil else {
                message = "A test is using the VM. Try again when it’s done."
                return
            }
        }
        self.base = base
        busy = true
        message = "Preparing private storage…"
        startup = Task {
            do {
                // POSIX descriptor locks are per process. Finish inspection
                // before taking the same base's lock for the private clone.
                await scanning?.value
                try Task.checkCancellation()
                let copy = try await Task.detached { try GuestDisk(base: base) }.value
                disk = copy
                try Task.checkCancellation()
                let configuration = try Self.configuration(for: copy)
                memorySize = configuration.memorySize
                supportsSuspend = (try? configuration.validateSaveRestoreSupport()) != nil
                let vm = VZVirtualMachine(configuration: configuration)
                vm.delegate = self
                message = "Starting macOS…"
                try await vm.start()
                guard vm.state == .running else { throw Failure("The Mac stopped during startup.") }
                let job = Activity(kind: .guest, hasViewer: true, project: GuestDisk.name(of: base))
                activity = job
                card = job.publish()
                message = nil
                if exclusive {
                    let view = VZVirtualMachineView()
                    view.virtualMachine = vm
                    screen = view
                }
                machine = vm
            } catch {
                finish(error is CancellationError ? nil : error)
            }
            startup = nil
        }
        #else
        message = "Isolated Macs require Apple silicon."
        #endif
    }

    // Pausing alone leaves the VM in memory. Save to this session's private
    // directory, stop the VM, and release the view's reference as well.
    func suspend() async {
        #if arch(arm64)
        guard supportsSuspend, let vm = machine, vm.canPause, let disk, transfer == nil, shutdown == nil else { return }
        message = nil
        let task = Task {
            defer { transfer = nil }
            do {
                try await vm.pause()
                try await vm.saveMachineStateTo(url: disk.savedState)
                // This stop keeps the disk and the menu item alive.
                vm.delegate = nil
                try await vm.stop()
                activity?.suspended = true
                _ = activity?.publish()
                machine = nil
            } catch {
                guard machine === vm else { return }
                vm.delegate = self
                try? FileManager.default.removeItem(at: disk.savedState)
                message = "Couldn’t suspend this Mac. \(error.localizedDescription)"
                if vm.canResume {
                    do { try await vm.resume() }
                    catch { message = "The Mac is paused. \(error.localizedDescription)" }
                }
            }
        }
        transfer = task
        await task.value
        #endif
    }

    func resume() async {
        #if arch(arm64)
        guard let disk, suspended || machine?.canResume == true, transfer == nil, shutdown == nil else { return }
        message = nil
        let task = Task {
            defer { transfer = nil }
            do {
                if let machine {
                    try await machine.resume()
                    return
                }
                let vm = VZVirtualMachine(configuration: try Self.configuration(for: disk))
                try await vm.restoreMachineStateFrom(url: disk.savedState)
                do { try await vm.resume() }
                catch {
                    if vm.canStop { try? await vm.stop() }
                    throw error
                }
                vm.delegate = self
                activity?.suspended = nil
                _ = activity?.publish()
                machine = vm
                try? FileManager.default.removeItem(at: disk.savedState)
            } catch {
                // Retain the saved state and private disk so the user can retry.
                message = "Couldn’t resume this Mac. \(error.localizedDescription)"
            }
        }
        transfer = task
        await task.value
        #endif
    }

    func stop() async {
        if let shutdown {
            await shutdown.value
            await cleanup?.value
            return
        }
        guard busy else { return }
        let task = Task {
            startup?.cancel()
            await startup?.value
            await transfer?.value
            guard let vm = machine else {
                if disk != nil { finish(nil) }
                return
            }
            do {
                if vm.canStop { try await vm.stop() }
                if machine === vm { finish(nil) }
            } catch {
                if machine === vm { finish(error) }
            }
        }
        shutdown = task
        await task.value
        shutdown = nil
        await cleanup?.value
    }

    private func finish(_ error: Error?) {
        machine?.delegate = nil
        screen?.virtualMachine = nil
        screen = nil
        machine = nil
        activity = nil
        if let card { try? FileManager.default.removeItem(at: card) }
        card = nil
        message = error.map { ($0 as? Failure)?.description ?? $0.localizedDescription } ?? Self.deleted
        let storage = disk
        disk = nil
        supportsSuspend = false
        if let storage, storage.compressed {
            // Wait for the view and the VM service to release their file
            // descriptors. Keep the process alive until ejection completes.
            cleanup = Task {
                let result = await Task.detached(priority: .utility) {
                    for attempt in 0...5 {
                        do {
                            try storage.remove()
                            return nil as String?
                        } catch {
                            if attempt == 5 { return String(describing: error) }
                            try? await Task.sleep(for: .milliseconds(400))
                        }
                    }
                    return nil
                }.value
                if let result { message = result; report(result) }
                cleanup = nil
                slot = nil
                busy = false
            }
            return
        }
        do { try storage?.remove() }
        catch { message = String(describing: error); report(String(describing: error)) }
        slot = nil
        busy = false
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        if virtualMachine === machine { finish(nil) }
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        if virtualMachine === machine { finish(error) }
    }
}
