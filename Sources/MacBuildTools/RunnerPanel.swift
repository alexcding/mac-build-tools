import SwiftUI

struct RunnerPanel: View {
    @ObservedObject var runner: NetworkRunner
    @State private var revoking: NetworkRunner.Client?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Remote Access").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Label(([places] + [status]).filter { !$0.isEmpty }.joined(separator: " · "), systemImage: "network")
                .foregroundStyle(.secondary).textSelection(.enabled)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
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
                        Text("Copy a new invitation. Run these commands on the sending Mac and paste the invitation when prompted. Pair once per Mac.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text("export PATH=\"/Applications/Mac Build Tools.app/Contents/MacOS:$PATH\"\nmbt hosts\nmbt pair mini").font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Button("Copy commands") {
                            let board = NSPasteboard.general
                            board.clearContents()
                            board.setString("export PATH=\"/Applications/Mac Build Tools.app/Contents/MacOS:$PATH\"\nmbt hosts\nmbt pair mini", forType: .string)
                        }.disabled(!runner.invitation.isEmpty)
                    }.padding(.top, 5)
                }.padding(.trailing, 6)
            }
        }
        .padding(22).frame(width: 580, height: 410)
        .onChange(of: runner.active) { if !runner.active { dismiss() } }
        .alert("Revoke this Mac?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
               presenting: revoking) { client in
            Button("Cancel", role: .cancel) {}
            Button("Revoke", role: .destructive) { runner.send("revoke", id: client.id) }
        } message: { client in
            Text("This will stop any test from \(client.name) and require a new invitation.")
        }
    }

    private var places: String {
        RelayDestination.allCases.filter(runner.sharing.contains).map(\.label).joined(separator: " and ")
    }

    private var status: String {
        if runner.stopping { return "Stopping and cleaning up…" }
        if !runner.active { return "Sharing off" }
        return runner.address.isEmpty ? "Starting…" : runner.address
    }
}
