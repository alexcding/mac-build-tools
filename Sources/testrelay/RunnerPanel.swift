import SwiftUI

struct RunnerPanel: View {
    @ObservedObject var runner: NetworkRunner
    @State private var confirm = false
    @State private var locations = false
    @State private var revoking: NetworkRunner.Client?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Test runner").font(.title2.bold())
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
                    Button("Start sharing") { confirm = true }.buttonStyle(.borderedProminent)
                }
            }
            if !runner.problem.isEmpty { Text(runner.problem).foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("One Xcode test run at a time", systemImage: "macmini")
                            .font(.headline)
                        Text("Each run gets a temporary project, build data and package caches. iOS tests use a new device that is deleted after testing.")
                        Text("Tests run as \(NSUserName()) on this desktop. They can access files, Keychain and network services. Only pair Macs and run projects you trust.")
                            .foregroundStyle(.secondary)
                    }.font(.callout).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(15).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                    HStack {
                        Text("Paired Macs").font(.headline)
                        Spacer()
                        Button("New invitation") { runner.send("invite") }
                            .disabled(runner.address.isEmpty || runner.stopping || !runner.invitation.isEmpty)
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
                    if runner.clients.isEmpty {
                        Text(runner.active ? "No Macs paired yet." : "Start sharing to manage paired Macs.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Connect from another Mac").font(.headline)
                        Text("Run these commands in Terminal on the other Mac. Paste the private invitation when prompted. Choose any short name in place of mini.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text("testrelay hosts\ntestrelay pair mini").font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Button("Copy CLI path") {
                            let board = NSPasteboard.general
                            board.clearContents()
                            board.setString(toolURL.path, forType: .string)
                        }.disabled(!runner.invitation.isEmpty)
                    }.padding(.top, 5)
                }.padding(.trailing, 6)
            }
        }.padding(24)
        .sheet(isPresented: $locations) { RunnerLocationsEditor() }
        .alert("Share this Mac for native tests?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Start sharing") { runner.start() }
        } message: {
            Text("This Mac will appear on the local network. Each paired Mac can run code with your account’s permissions until you revoke it. Closing this window keeps sharing active. Quit the app to stop.")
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
        if !runner.active { return "Sharing off" }
        return runner.address.isEmpty ? "Starting…" : runner.address
    }
}
