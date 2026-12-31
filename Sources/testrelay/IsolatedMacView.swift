import SwiftUI
import Virtualization

// Each window has its own process and lifetime, even when opened from the
// workspace Dock. Never reuse the current workspace as the guest.
@MainActor
func launchIsolatedMac() {
    let process = Process()
    process.executableURL = toolURL
    process.arguments = ["display", "--isolated"]
    process.currentDirectoryURL = FileManager.default.temporaryDirectory
    process.standardInput = FileHandle.nullDevice
    do { try process.run() }
    catch { NSAlert(error: error).runModal() }
}

struct IsolatedMacView: View {
    @ObservedObject var desktop: VirtualDesktop
    @ObservedObject var guest: IsolatedMac
    @State private var storage: Int64?
    @State private var hostMemory: Int64?
    @State private var displayError: String?

    var body: some View {
        VStack(spacing: 0) {
            if let vm = guest.machine {
                GuestDisplay(machine: vm, resolution: desktop.resolution, error: $displayError)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
                    .allowsHitTesting(!guest.transferring)
                    .task(id: ObjectIdentifier(vm), priority: .utility) {
                        storage = nil
                        hostMemory = nil
                        guard let disk = guest.disk else { return }
                        let process = await Task.detached { SessionUsage.GuestProcess(disk: disk.disk) }.value
                        while !Task.isCancelled {
                            let bytes = await Task.detached { SessionUsage.storage(in: disk.root)?.privateBytes }.value
                            guard !Task.isCancelled else { return }
                            hostMemory = process?.hostBytes
                            storage = bytes
                            try? await Task.sleep(for: .seconds(5))
                        }
                    }
                if let issue = guest.message ?? displayError { Text(issue).foregroundStyle(.secondary).padding(8) }
                Divider()
                HStack(spacing: 10) {
                    Label(guest.activity?.project ?? "Isolated Mac", systemImage: "lock")
                        .lineLimit(1).truncationMode(.middle).layoutPriority(-1)
                    Spacer(minLength: 0)
                    if let hostMemory {
                        Label("\(Double(hostMemory) / 1_073_741_824, specifier: "%.2f") GiB RAM", systemImage: "memorychip")
                            .monospacedDigit()
                            .help("Host memory footprint of this VM and viewer. The guest is assigned \(guest.memorySize >> 30) GiB.")
                    } else {
                        Label("\(guest.memorySize >> 30) GiB assigned", systemImage: "memorychip")
                            .help("Memory assigned to the guest. The host footprint is unavailable.")
                    }
                    if let storage {
                        Label("\(ByteCountFormatter.string(fromByteCount: storage, countStyle: .file)) private", systemImage: "internaldrive")
                            .lineLimit(1).layoutPriority(-0.5)
                            .help("Private disk space used by this session")
                    }
                    Divider().frame(height: 18)
                    if guest.transferring {
                        ProgressView().controlSize(.small).accessibilityLabel("Saving the session")
                    } else if vm.canResume {
                        Button("Resume") { Task { await guest.resume() } }
                    } else {
                        Button("Suspend") { Task { await guest.suspend() } }
                            .disabled(!guest.supportsSuspend)
                            .help("Save this session to disk and free its VM memory")
                    }
                    Button("Stop & delete") { Task { await guest.stop() } }
                    ViewerControls(desktop: desktop).disabled(guest.transferring)
                }.padding(.horizontal, 14).frame(height: 46)
            } else if guest.suspended {
                VStack(spacing: 16) {
                    Image(systemName: "moon.zzz").font(.system(size: 40, weight: .light)).foregroundStyle(.tint)
                    Text("\(guest.activity?.project ?? "Mac") suspended").font(.title.bold())
                    Text("This desktop is saved to disk. The VM has released its memory. Closing this window deletes the session.")
                        .fixedSize(horizontal: false, vertical: true)
                    if let issue = guest.message { Text(issue).foregroundStyle(.secondary).textSelection(.enabled) }
                    if guest.transferring {
                        ProgressView("Resuming…").controlSize(.small)
                    } else {
                        HStack(spacing: 10) {
                            Button("Stop & delete") { Task { await guest.stop() } }
                            Button("Resume") { Task { await guest.resume() } }.buttonStyle(.borderedProminent)
                        }
                    }
                }.multilineTextAlignment(.center).frame(maxWidth: 390).padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "macwindow").font(.system(size: 40, weight: .light)).foregroundStyle(.tint)
                    Text("Isolated Mac").font(.title.bold())
                    if guest.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        if guest.images.isEmpty {
                            Text("Choose a shut-down Mac with Xcode for UI tests. To run Simulator, the guest also needs an iOS runtime.")
                                .frame(maxWidth: 380).fixedSize(horizontal: false, vertical: true)
                        } else {
                            imageList
                        }
                        HStack(spacing: 10) {
                            Button("Choose VM Folder…", action: choose)
                            if let folder = guest.library {
                                Button("Show in Finder") { NSWorkspace.shared.open(folder) }
                                    .help(folder.path)
                                Button(action: guest.refreshLibrary) { Image(systemName: "arrow.clockwise") }
                                    .accessibilityLabel("Refresh images").help("Refresh images")
                            }
                        }
                    }
                    if let message = guest.message {
                        Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Divider()
                    Text("Each session has its own desktop and input. Closing the window discards its changes. The base image and your local simulators stay untouched.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.multilineTextAlignment(.center).frame(maxWidth: 510).padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(minWidth: 720, minHeight: 480)
    }

    private var imageList: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(guest.images) { image in
                    HStack(spacing: 12) {
                        Image(systemName: "internaldrive").font(.title2).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(image.name).font(.headline).lineLimit(1).truncationMode(.middle)
                            Text("\(ByteCountFormatter.string(fromByteCount: image.diskBytes, countStyle: .file)) \(image.compressed ? "compressed base" : "base") · \(image.memory >> 30) GiB RAM")
                                .font(.callout).foregroundStyle(.secondary)
                            if image.runtimeBytes > 0 {
                                Text("+ \(ByteCountFormatter.string(fromByteCount: image.runtimeBytes, countStyle: .file)) simulator layer")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.help(image.id.path)
                        Spacer()
                        Button("Start Private Copy") { start(image.id) }.buttonStyle(.borderedProminent)
                            .accessibilityHint("Start \(image.name) in a new disposable session")
                    }.padding(.horizontal, 16).frame(height: image.runtimeBytes > 0 ? 88 : 72)
                        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                }
            }
        }.frame(height: CGFloat(min(2, guest.images.count) * 80 - 8))
    }

    private func start(_ base: URL) {
        displayError = nil
        guest.start(base: base)
    }

    static func folderPicker(in library: URL?) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Start Private Copy"
        panel.message = "Choose a shut-down Tart Mac or a compressed Mac Build Tools base. New Folder creates an empty folder for VM files."
        panel.directoryURL = library
        return panel
    }

    private func choose() {
        let panel = Self.folderPicker(in: guest.library)
        if panel.runModal() == .OK, let base = panel.url { start(base) }
    }
}

struct GuestDisplay: NSViewRepresentable {
    let machine: VZVirtualMachine
    let resolution: ViewerResolution
    @Binding var error: String?
    /// A screen its owner keeps while this view comes and goes.
    var kept: VZVirtualMachineView?

    func makeCoordinator() -> Bool { kept != nil }

    func makeNSView(context: Context) -> VZVirtualMachineView {
        if let kept { return kept }
        let view = VZVirtualMachineView()
        view.virtualMachine = machine
        return view
    }

    func updateNSView(_ view: VZVirtualMachineView, context: Context) {
        let automatic = resolution == .automatic
        if view.automaticallyReconfiguresDisplay != automatic {
            view.automaticallyReconfiguresDisplay = automatic
        }
        var issue: String?
        if let size = resolution.size, let display = machine.graphicsDevices.first?.displays.first,
           display.sizeInPixels != size {
            do { try display.reconfigure(sizeInPixels: size) }
            catch { issue = error.localizedDescription }
        }
        if error != issue { DispatchQueue.main.async { self.error = issue } }
    }

    static func dismantleNSView(_ view: VZVirtualMachineView, coordinator kept: Bool) {
        if !kept { view.virtualMachine = nil }
    }
}
