import SwiftUI

struct TartStatus: Decodable {
    let supported: Bool
    let tart: String?
    let templateBytes: Int64
    let iosRuntimeBytes: Int64
    let canInstallRuntime: Bool
    let issue: String?
    /// Where VM images are kept, once chosen.
    var folder: String?
    var ready: Bool { supported && tart != nil && templateBytes > 0 && issue == nil }
    var subtitle: String {
        if !supported { return "Requires macOS 27 on Apple silicon" }
        if tart == nil { return "Install Tart to get started" }
        if !ready { return folder == nil ? "Choose a folder for VM images" : "Set up a macOS template" }
        return iosRuntimeBytes > 0 ? "macOS and iOS ready" : "macOS ready"
    }
}

struct TartSetup: View {
    @Binding var status: TartStatus?
    @ObservedObject var installer: Console
    /// What the installer is doing. The page keeps it, so a check outlives this view.
    @Binding var operation: String
    @State private var confirm = false
    @State private var error = ""
    let locked: Bool

    /// A check and a finished setup need no words.
    private var quiet: Bool {
        if !error.isEmpty { return false }
        if status == nil && (!installer.running || operation == "status") { return true }
        return status?.ready == true && status?.canInstallRuntime == false && (!installer.running || operation == "status")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !quiet { row.padding(.vertical, 12) }
        }
        .task { if !installer.running && toolURL.lastPathComponent == "MacBuildTools" { execute("status") } }
        .onChange(of: installer.running) {
            guard !installer.running else { return }
            if installer.passed == true {
                if operation == "status" {
                    status = try? JSONDecoder().decode(TartStatus.self, from: Data(installer.text.utf8))
                    if status == nil { error = "Could not read the VM setup." }
                } else { execute("status") }
            } else if installer.passed == false { error = String(installer.text.suffix(450)) }
        }
        .alert("Install \(component)?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Install") { execute(installAction) }
        } message: {
            Text(installAction == "install-tart" ? "Download the verified Tart tool (24 MB) for this account." :
                 installAction == "install-template" ? "Download 70.3 GB and prepare an Xcode 27.3 Mac in \(status?.folder ?? "your VM folder"). Allow 135 GB of free space." :
                 "Download the iOS runtime inside a temporary Mac and save a separate iOS template. This can take several gigabytes.")
        }
    }

    private var row: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if installer.running && operation != "status" {
                    ProgressView().controlSize(.small)
                    Text("Setting up \(component)…")
                    Spacer()
                    Button("Cancel") { installer.cancel() }
                } else {
                    Image(systemName: status?.ready == true ? "checkmark.circle.fill" : "info.circle")
                        .foregroundStyle(status?.ready == true ? Color.green : .secondary)
                    Text(status?.subtitle ?? "Tart setup unavailable")
                    Spacer()
                    if let status, status.supported {
                        if status.tart != nil && status.folder == nil {
                            // The page asks for the folder.
                        } else if status.tart == nil || (!status.ready && status.issue == nil) || status.canInstallRuntime {
                            Button("Install \(component)") { confirm = true }.disabled(locked)
                        }
                    }
                    Button { execute("status") } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh setup")
                }
            }.font(.callout)
            if !error.isEmpty || status?.issue != nil {
                Text(error.isEmpty ? status?.issue ?? "" : error)
                    .font(.callout).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
            }
        }
    }

    private var installAction: String {
        status?.tart == nil ? "install-tart" : status?.ready == true ? "install-runtime" : "install-template"
    }
    private var component: String {
        switch installAction {
        case "install-tart": "Tart"
        case "install-template": "Xcode template"
        default: "iOS runtime"
        }
    }
    private func execute(_ action: String) {
        error = ""
        operation = action
        installer.start(["vm", action], cwd: .temporaryDirectory)
    }

}
