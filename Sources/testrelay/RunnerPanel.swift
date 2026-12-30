import SwiftUI

struct RunnerPanel: View {
    @ObservedObject var runner: NetworkRunner
    var ready = true
    @State private var confirm = false
    @State private var locations = false
    @State private var revoking: NetworkRunner.Client?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Receive tests from another Mac").font(.title2.bold())
                    HStack(spacing: 6) {
                        Circle().fill(runner.address.isEmpty || runner.stopping ? Color.secondary : Color.green)
                            .frame(width: 8, height: 8)
                        Text(status).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Spacer()
                Button { locations = true } label: {
                    Label("Locations…", systemImage: "folder")
                }
                if runner.active {
                    Button("Stop sharing") { runner.stop() }.disabled(runner.stopping)
                } else {
                    Button("Start sharing") { confirm = true }.buttonStyle(.borderedProminent).disabled(!ready)
                }
            }
            if !runner.problem.isEmpty { Text(runner.problem).foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(runner.useTart ? "One disposable VM per test run" : "One Xcode test at a time", systemImage: runner.useTart ? "square.stack.3d.up" : "macmini").font(.headline)
                        Text(runner.useTart ? "Each project runs in an offline Mac. iOS tests need the iOS template. Build locations inside the guest are temporary." : "Paired Macs can run code as you, including tests that use this desktop and access your files. Only pair Macs you trust.")
                            .foregroundStyle(.secondary)
                        if runner.active { Text("Stop sharing to change the environment.").fontWeight(.medium) }
                    }.font(.callout).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(15).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                    if runner.active {
                        HStack {
                            Text("Paired Macs").font(.headline)
                            Spacer()
                            Button("New invitation") { runner.send("invite") }
                                .disabled(runner.address.isEmpty || runner.stopping || !runner.invitation.isEmpty)
                        }
                    }
                    if !runner.invitation.isEmpty {
                        HStack {
                            Text("Private • Single use • 5 minutes").font(.callout)
                            Spacer()
                            Button("Cancel") { runner.send("close") }
                            Button(runner.copied ? "Copied" : "Copy invitation") { runner.copyInvitation() }
                                .buttonStyle(.borderedProminent)
                        }.padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                    }
                    ForEach(runner.clients) { client in
                        HStack {
                            Image(systemName: "desktopcomputer")
                            VStack(alignment: .leading) {
                                Text(client.name).lineLimit(1).truncationMode(.middle)
                                Text("\(client.state) • \(String(client.id.prefix(8)))").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if client.state != "Ready" {
                                Button("Cancel test") { runner.send("cancel", id: client.id) }
                            }
                            Button("Revoke") { revoking = client }
                        }
                        Divider()
                    }
                    if runner.clients.isEmpty && runner.active {
                        Text("No Macs paired yet.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Connect another Mac").font(.headline)
                        Text("Start sharing, then copy a new invitation. Run these commands on the sending Mac and paste the invitation when prompted. Pair once per Mac.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text("export PATH=\"/Applications/TestRelay.app/Contents/MacOS:$PATH\"\ntestrelay hosts\ntestrelay pair mini").font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Button("Copy commands") {
                            let board = NSPasteboard.general
                            board.clearContents()
                            board.setString("export PATH=\"/Applications/TestRelay.app/Contents/MacOS:$PATH\"\ntestrelay hosts\ntestrelay pair mini", forType: .string)
                        }.disabled(!runner.invitation.isEmpty)
                    }.padding(.top, 5)
                }.padding(.trailing, 6)
            }
        }
        .sheet(isPresented: $locations) { RunnerLocationsEditor() }
        .alert(runner.useTart ? "Share disposable Tart VMs?" : "Share this Mac for native tests?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Start sharing") { runner.start() }
        } message: {
            Text(runner.useTart ? "Paired Macs can start offline VMs here. Each VM is deleted after testing. Sharing stays on when you close this window." : "All paired Macs, including those paired for Tart, can run code with your account’s permissions. Closing the window keeps sharing active.")
        }
        .alert("Revoke this Mac?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
               presenting: revoking) { client in
            Button("Cancel", role: .cancel) {}
            Button("Revoke", role: .destructive) { runner.send("revoke", id: client.id) }
        } message: { client in
            Text("This will stop any test from \(client.name) and require a new invitation.")
        }
    }

    private var status: String {
        if runner.stopping { return "Stopping and cleaning up…" }
        if !runner.active { return "Sharing is off" }
        return runner.address.isEmpty ? "Starting…" : runner.address
    }
}
