import SwiftUI

struct TartStatus: Decodable {
    let supported: Bool
    let tart: String?
    let templateBytes: Int64
    let iosRuntimeBytes: Int64
    let canInstallRuntime: Bool
    let issue: String?
    var ready: Bool { supported && tart != nil && templateBytes > 0 && issue == nil }
    var subtitle: String {
        if !supported { return "Requires macOS 27 on Apple silicon" }
        if tart == nil { return "Install Tart to get started" }
        if !ready { return "Set up a macOS template" }
        return iosRuntimeBytes > 0 ? "macOS and iOS ready" : "macOS ready"
    }
}

struct EnvironmentView: View {
    @ObservedObject var runner: NetworkRunner
    @Binding var status: TartStatus?
    @ObservedObject var installer: Console
    @State private var operation = ""
    @State private var confirm = false
    @State private var error = ""
    let locked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                option(false, "This Mac", "desktopcomputer", "Use installed tools and this desktop.")
                option(true, "Tart VM", "square.3.layers.3d", "Start a clean Mac for every run.")
            }.disabled(locked || installer.running)
            if runner.useTart {
                HStack(spacing: 10) {
                    if installer.running {
                        ProgressView().controlSize(.small)
                        Text(operation == "status" ? "Checking setup…" : "Setting up \(component)…")
                        Spacer()
                        if operation != "status" { Button("Cancel") { installer.cancel() } }
                    } else {
                        Image(systemName: status?.ready == true ? "checkmark.circle.fill" : "info.circle")
                            .foregroundStyle(status?.ready == true ? Color.green : .secondary)
                        Text(status?.subtitle ?? "Tart setup unavailable")
                        Spacer()
                        if let status, status.supported {
                            if status.ready {
                                Button("Open desktop…", action: launchIsolatedMac).help("Start a separate interactive session from a template")
                            }
                            if status.tart == nil || (!status.ready && status.issue == nil) || status.canInstallRuntime {
                                Button("Install \(component)…") { confirm = true }.disabled(locked)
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
        .task(id: runner.useTart) { if runner.useTart && !installer.running && toolURL.lastPathComponent == "testrelay" { execute("status") } }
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
                 installAction == "install-template" ? "Download 70.3 GB and prepare an Xcode 27.3 Mac in Documents/TestRelay/VMs. Allow 135 GB of free space." :
                 "Download the iOS runtime inside a temporary Mac and save a separate iOS template. This can take several gigabytes.")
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
        if action == "status" { status = nil }
        installer.start(["vm", action], cwd: .temporaryDirectory)
    }

    private func option(_ vm: Bool, _ title: String, _ icon: String, _ detail: String) -> some View {
        let selected = runner.useTart == vm
        let tint = vm ? Color.indigo : Color.blue
        return Button {
            runner.useTart = vm
        } label: {
            HStack(spacing: 13) {
                Image(systemName: icon).font(.system(size: 23, weight: .medium))
                    .foregroundStyle(tint).frame(width: 44, height: 44)
                    .background(tint.opacity(0.11), in: .rect(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.system(size: 15, weight: .semibold))
                    Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(selected ? tint : .secondary.opacity(0.45))
            }.padding(16).frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
                .background(selected ? tint.opacity(0.06) : Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 15))
                .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(selected ? tint : .secondary.opacity(0.2), lineWidth: selected ? 1.6 : 1))
                .contentShape(.rect)
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
