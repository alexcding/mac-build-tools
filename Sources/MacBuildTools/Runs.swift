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
    /// A phase, and when it began.
    struct Step: Decodable, Equatable, Sendable {
        let name: String
        let at: Date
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
    /// The same for every worktree of a repository. A run from before 0.3.7 has none.
    var repository: String?
    var root: String?
    var plan: String?
    var os: String?
    /// A run from before 0.3.12 has none.
    var steps: [Step]?
    /// How many bytes went to the other Mac.
    var sent: Int64?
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

    /// The one line under a project's name.
    func line(alive: Bool, now: Date = Date()) -> String {
        let outcome = outcome(alive: alive)
        if isApp {
            switch outcome {
            case .running where phase == "Open":
                return "App open, " + Duration.seconds(max(60, now.timeIntervalSince(started))).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
            case .running: return phase == "Queued" ? "Waiting to open" : "Opening the app"
            case .failed: return opened == true ? "App quit with an error" : "App couldn’t open"
            default: return "App closed"
            }
        }
        switch outcome {
        case .running: return tests.isEmpty ? (phase == "Queued" ? "Waiting to test" : phase + "…") : "Testing, \(passed) passed" + (failed > 0 ? ", \(failed) failed" : "")
        case .passed: return tests.isEmpty ? "Tests passed" : "\(passed) test\(passed == 1 ? "" : "s") passed"
        case .failed: return failed > 0 ? "\(failed) of \(tests.count) test\(tests.count == 1 ? "" : "s") failed" : "Tests couldn’t finish"
        case .stopped: return "Tests stopped"
        }
    }

    /// What it takes to do the same again, or nil once its folder is gone.
    var again: [String]? {
        guard let host, let root, !root.isEmpty, path.hasPrefix(root + "/"), FileManager.default.fileExists(atPath: path) else { return nil }
        return [isApp ? "run" : "test", "--host", host, "--project", String(path.dropFirst(root.count + 1)), "--scheme", scheme]
            + [("--plan", plan), ("--ios", device), ("--os", os)].flatMap { key, value in value.map { $0.isEmpty ? [] : [key, $0] } ?? [] }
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

    /// Its page follows at once, not at the window's next look.
    func stop(_ run: TestRun, _ runner: NetworkRunner) {
        run.stop(runner)
        Task {
            for _ in 0..<8 where run.alive {
                try? await Task.sleep(for: .milliseconds(100))
            }
            refresh()
        }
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

/// What goes to another Mac, written by runner_choices.py.
struct SentWork: Decodable, Equatable, Sendable {
    struct Project: Decodable, Equatable, Sendable {
        let name: String
        let path: String
        var tests: Bool?
        var apps: Bool?
        var used: Double?
    }
    var on = false
    var host: String?
    var tests = true
    var apps = true
    var projects: [String: Project] = [:]

    init() {}
    private enum Keys: String, CodingKey { case on, host, tests, apps, projects }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        on = try values.decodeIfPresent(Bool.self, forKey: .on) ?? false
        host = try values.decodeIfPresent(String.self, forKey: .host)
        tests = try values.decodeIfPresent(Bool.self, forKey: .tests) ?? true
        apps = try values.decodeIfPresent(Bool.self, forKey: .apps) ?? true
        projects = try values.decodeIfPresent([String: Project].self, forKey: .projects) ?? [:]
    }

    static func load(_ folder: URL) -> Self {
        if let data = try? Data(contentsOf: folder.appendingPathComponent("agents.json")), let work = try? JSONDecoder().decode(Self.self, from: data) { return work }
        var work = Self()
        // Before 0.3.7 the choice was one name.
        if let name = (try? String(contentsOf: folder.appendingPathComponent("agents-host"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            work.on = true
            work.host = name
        }
        return work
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
    @Published private(set) var work = SentWork()
    @Published private(set) var problem = ""
    @Published private(set) var changing = false
    /// A project whose test or app is starting again, and what went wrong with it.
    @Published private(set) var starting: Set<String> = []
    @Published private(set) var problems: [String: String] = [:]
    let directory: URL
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
        let set = SentWork.load(directory.deletingLastPathComponent())
        if set != work { work = set }
    }

    /// The Mac the switch is for. A Mac that is no longer paired gives way to one that is.
    var used: Mac? { macs.first { $0.id == work.host } ?? macs.first }
    var on: Bool { work.on && macs.contains { $0.id == work.host } }

    /// On adds the hook and skill to Claude's and Codex's own settings, off takes them away.
    func use(_ name: String?) { change(name.map { ["--host", $0] } ?? ["--off"]) }
    func use(_ name: String, only kind: String) { change(["--host", name] + ["tests", "apps"].flatMap { ["--" + $0, $0 == kind ? "on" : "off"] }) }
    func allow(_ kind: String, _ on: Bool, project: String? = nil) {
        change(["--" + kind, on ? "on" : "off"] + (project.map { ["--project", $0] } ?? []))
    }
    /// Its choices, its results and its copies on the other Mac go. Its own files stay.
    func remove(_ project: String) { problems[project] = nil; change(["--remove", project], about: project) }

    private func change(_ arguments: [String], about project: String? = nil) {
        guard !changing else { return }
        changing = true
        problem = ""
        Task {
            let (failed, text) = await Task.detached { PairSheet.told(["agents"] + arguments) }.value
            let failure = failed ? Self.plain(text) : ""
            changing = false
            if let project {
                problems[project] = failure.isEmpty ? nil : failure
                // The project is gone from the list, so this is said under the switch.
                if !failed, text.contains("could not be deleted") { problem = text }
            } else { problem = failure }
            reload()
        }
    }

    nonisolated private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "Mac Build Tools runner failed. ", with: "")
    }

    /// Runs the project's last test, or opens its app, once more with what is on disk now.
    func again(_ run: TestRun) {
        guard let project = run.repository, let arguments = run.again, let root = run.root, !starting.contains(project) else { return }
        let process = Process(), errors = Pipe()
        process.executableURL = toolURL
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        problems[project] = nil
        do { try process.run() } catch { problems[project] = error.localizedDescription; return }
        starting.insert(project)
        Task {
            // Its own record shows it from here. The button is back once that had time to appear.
            try? await Task.sleep(for: .seconds(3))
            starting.remove(project)
        }
        Task {
            let text = await Task.detached {
                // Read to the end, so the command never waits on a full pipe.
                var tail = Data()
                while case let data = errors.fileHandleForReading.availableData, !data.isEmpty { tail = Data((tail + data).suffix(2000)) }
                process.waitUntilExit()
                return String(decoding: tail, as: UTF8.self)
            }.value
            // A failed test has its results. This is what kept it from running.
            if let line = text.split(separator: "\n").last(where: { $0.hasPrefix("Mac Build Tools runner failed. ") }) { problems[project] = Self.plain(String(line)) }
        }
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
                Text("On the other Mac, open Mac Build Tools and choose Settings, then Invite a Mac. Copy the invitation and paste it here. It works once, within five minutes.")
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
        let (failed, text) = told(arguments, input: input)
        return failed ? text : nil
    }

    nonisolated static func told(_ arguments: [String], input: String = "") -> (failed: Bool, text: String) {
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
            return (process.terminationStatus != 0, String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)))
        } catch { return (true, (error as? Failure)?.description ?? error.localizedDescription) }
    }
}
