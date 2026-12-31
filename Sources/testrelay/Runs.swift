import AppKit
import Darwin
import SwiftUI

/// One submitted test, written by runner_records.py. Only this login can read it.
struct TestRun: Identifiable, Decodable, Equatable, Sendable {
    struct Test: Identifiable, Decodable, Equatable, Sendable {
        let name: String
        let state: String
        var seconds: Double?
        var message: String?
        var id: String { name }
    }
    /// The paired Mac that sent this test here.
    struct Sender: Decodable, Equatable, Sendable {
        let id: String
        let name: String
    }
    enum Outcome { case running, passed, failed, stopped }

    let id: String
    /// "app" for an app opened to be used. Everything else is a test.
    var kind: String?
    /// The app was up, so what went wrong after is its own.
    var opened: Bool?
    let pid: pid_t
    let project: String
    let scheme: String
    let path: String
    let branch: String
    var engine: String?
    var host: String?
    var device: String?
    let phase: String
    /// The build step under way.
    var now: String?
    let started: Date
    var launched: Date?
    var sender: Sender?
    var ended: Date?
    var code: Int?
    var stopped: Bool?
    var result: String?
    var problem: String?
    let tests: [Test]

    static var directory: URL { RunnerLocations.file.deletingLastPathComponent().appendingPathComponent("Runs") }

    /// The process may be gone, and its number reused, while the record still says running.
    var alive: Bool {
        guard ended == nil, pid > 1 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { return false }
        return abs(Double(info.pbi_start_tvsec) - (launched ?? started).timeIntervalSince1970) < 60
    }

    var isApp: Bool { kind == "app" }

    func count(_ state: String) -> Int { tests.lazy.filter { $0.state == state }.count }
    var passed: Int { count("passed") }
    var failed: Int { count("failed") }
    var current: String? { tests.last { $0.state == "running" }?.name }
    /// The test or the build step under way.
    var activity: String? { current ?? (phase != "Testing" && now?.isEmpty == false ? now : nil) }
    var place: String { host ?? (engine == "tart" ? "Tart VM" : "This Mac") }

    var environment: RelayDestination { engine == "tart" ? .tart : .mac }
    var origin: String { sender.map { "From \($0.name)" } ?? "\(branch) on \(place)" }

    func outcome(alive: Bool) -> Outcome {
        if alive { return .running }
        if ended == nil || stopped == true { return .stopped }
        return code == 0 ? .passed : .failed
    }

    func summary(alive: Bool) -> String {
        if isApp {
            switch outcome(alive: alive) {
            case .running: return phase == "Open" ? "Open" : phase + "…"
            case .stopped: return ended == nil ? "Interrupted" : "Closed"
            case .passed: return "Closed"
            case .failed: return opened == true ? "Quit with an error" : "Couldn’t open"
            }
        }
        switch outcome(alive: alive) {
        case .running: return tests.isEmpty ? phase + "…" : "\(passed) passed" + (failed > 0 ? ", \(failed) failed" : "")
        case .stopped: return ended == nil ? "Interrupted" : "Stopped"
        case .passed: return tests.isEmpty ? "Passed" : "\(passed) passed"
        case .failed: return failed > 0 ? "\(failed) of \(tests.count) failed" : "Couldn’t finish"
        }
    }

    /// A test sent by another Mac runs inside the sharing service, which stays up.
    @MainActor func stop(_ runner: NetworkRunner) {
        if let sender { runner.send("cancel", id: sender.id) } else if alive { kill(pid, SIGINT) }
    }

    static func load(from directory: URL = directory) -> [Self] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file), let run = try? decoder.decode(Self.self, from: data),
                  run.id == file.deletingPathExtension().lastPathComponent else { return nil }
            return run
        }.sorted { $0.started > $1.started }
    }
}

@MainActor
final class RunStore: ObservableObject {
    @Published private(set) var runs: [TestRun] = []
    @Published private(set) var live: Set<String> = []
    @Published private(set) var frame: Data?
    /// The run whose screen is on show. The VM copies its display only while this is set.
    var watching: String? { didSet { if watching != oldValue { frame = nil } } }
    let directory: URL
    private var loading = false

    init(directory: URL = TestRun.directory) { self.directory = directory }

    var running: [TestRun] { runs.filter { live.contains($0.id) } }
    var finished: [TestRun] { runs.filter { !live.contains($0.id) } }

    func refresh() {
        guard !loading else { return }
        loading = true
        Task { await load(); loading = false }
    }

    func load() async {
        let directory = directory, watching = watching
        let (next, alive, image) = await Task.detached(priority: .utility) { () -> ([TestRun], Set<String>, Data?) in
            let runs = TestRun.load(from: directory)
            let alive = Set(runs.filter(\.alive).map(\.id))
            guard let watching, alive.contains(watching) else { return (runs, alive, nil) }
            let file = directory.appendingPathComponent(watching)
            try? Data().write(to: file.appendingPathExtension("watch"))
            return (runs, alive, try? Data(contentsOf: file.appendingPathExtension("jpg")))
        }.value
        if next != runs { runs = next }
        if alive != live { live = alive }
        if self.watching == watching, image != frame { frame = image }
    }

    /// Xcode doesn't say how many tests are coming. The scheme's last complete run is the best guess.
    func expected(_ run: TestRun) -> Int? {
        let complete = finished.filter { $0.project == run.project && $0.scheme == run.scheme
            && $0.ended != nil && $0.stopped != true && !$0.tests.isEmpty }
        return (complete.first { $0.path == run.path } ?? complete.first)?.tests.count
    }
}

/// Macs this one can send tests to. Their tokens stay in the files.
@MainActor
final class PairedMacs: ObservableObject {
    struct Mac: Identifiable, Equatable {
        let id: String
        let pin: String
    }
    private struct Peer: Decodable { let pin: String }
    @Published private(set) var macs: [Mac] = []
    @Published private(set) var nearby: Set<String>?
    /// Where `mbt test` goes when it names no Mac. Nil is this Mac.
    @Published private(set) var chosen: String?
    /// Where Claude and Codex send full tests and Mac apps. Nil is this Mac.
    @Published private(set) var agents: String?
    @Published private(set) var agentsProblem = ""
    @Published private(set) var settingAgents = false
    let directory: URL
    private var choice: URL { directory.deletingLastPathComponent().appendingPathComponent("default-server") }
    private var searched = Date.distantPast
    private var searching = false

    init(directory: URL = RunnerLocations.file.deletingLastPathComponent().appendingPathComponent("Runners")) {
        self.directory = directory
        reload()
    }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let next = files.filter { $0.pathExtension == "json" }.compactMap { file -> Mac? in
            guard let data = try? Data(contentsOf: file),
                  let peer = try? JSONDecoder().decode(Peer.self, from: data) else { return nil }
            return Mac(id: file.deletingPathExtension().lastPathComponent, pin: peer.pin)
        }.sorted { $0.id < $1.id }
        if next != macs { macs = next; searched = .distantPast }
        let name = (try? String(contentsOf: choice, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = name.flatMap { name in next.contains { $0.id == name } ? name : nil }
        if now != chosen { chosen = now }
        let set = (try? String(contentsOf: directory.deletingLastPathComponent().appendingPathComponent("agents-host"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let helped = set.flatMap { name in next.contains { $0.id == name } ? name : nil }
        if helped != agents { agents = helped }
    }

    /// Adds or takes away the hook and skill in Claude's and Codex's own settings.
    func sendAgents(_ name: String?) {
        guard !settingAgents else { return }
        settingAgents = true
        agentsProblem = ""
        Task {
            let failure = await Task.detached { PairSheet.run(["agents"] + (name.map { ["--host", $0] } ?? ["--off"])) }.value
            settingAgents = false
            agentsProblem = failure?.replacingOccurrences(of: "Mac Build Tools runner failed. ", with: "") ?? ""
            reload()
        }
    }

    func choose(_ name: String?) {
        if let name { try? name.write(to: choice, atomically: true, encoding: .utf8) }
        else { try? FileManager.default.removeItem(at: choice) }
        reload()
    }

    /// Looks on the network only when there is a paired Mac to look for, at most once a minute.
    func refresh() {
        reload()
        guard !macs.isEmpty, !searching, Date().timeIntervalSince(searched) > 60 else { return }
        searching = true
        searched = Date()
        Task {
            nearby = await Task.detached(priority: .utility) { () -> Set<String>? in
                guard let text = try? RunnerDiscovery.browse(),
                      let list = try? JSONDecoder().decode([RunnerDiscovery.Address].self, from: Data(text.utf8)) else { return nil }
                return Set(list.map(\.pin))
            }.value
            searching = false
        }
    }

    func status(_ mac: Mac, running: [TestRun]) -> String {
        if let run = running.first(where: { $0.host == mac.id }) { return run.isApp ? "Running" : "Testing" }
        guard let nearby else { return "" }
        return nearby.contains(mac.pin) ? "Ready" : "Not found"
    }
}

/// Pair from the sending Mac. The invitation goes through a pipe and never appears in the arguments.
struct PairSheet: View {
    @ObservedObject var macs: PairedMacs
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var invitation = ""
    @State private var problem = ""
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Add a Mac").font(.title2.bold())
                Text("On the other Mac, open Mac Build Tools, select This Mac and turn on Accept work. Then open Settings, choose Invite a Mac or Manage, and make a new invitation. It works once and expires in five minutes.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Form {
                TextField("Name", text: $name, prompt: Text("mini"))
                SecureField("Invitation", text: $invitation, prompt: Text("Paste the invitation"))
            }.formStyle(.columns)
            if !problem.isEmpty {
                Text(problem).foregroundStyle(.red).font(.callout).textSelection(.enabled).lineLimit(3)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Pair") { pair() }.keyboardShortcut(.defaultAction)
                    .disabled(working || name.trimmingCharacters(in: .whitespaces).isEmpty || invitation.isEmpty)
            }
        }.padding(22).frame(width: 440)
    }

    private func pair() {
        working = true
        problem = ""
        let alias = name.trimmingCharacters(in: .whitespaces)
        let secret = invitation.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let failure = await Task.detached { Self.run(["pair", alias], input: secret + "\n") }.value
            working = false
            if let failure { problem = failure; return }
            macs.refresh()
            dismiss()
        }
    }

    /// Returns what went wrong, or nothing.
    nonisolated static func run(_ arguments: [String], input: String = "") -> String? {
        do {
            let process = Process(), stdin = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-IB", try RunnerDiscovery.script().path] + arguments
            process.standardInput = stdin
            process.standardOutput = output
            process.standardError = output
            try process.run()
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return process.terminationStatus == 0 ? nil
                : String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))
        } catch { return (error as? Failure)?.description ?? error.localizedDescription }
    }
}
