import SwiftUI

/// How a Mac runs tests from other Macs. The same options here and on a paired Mac.
struct RunnerOptions: Decodable, Equatable, Sendable {
    /// Nil where the other Mac's version runs one at a time.
    var runs: Int? = 2
    var jobs = 2
    var mirror = true
    var cache = true
    var storageGB = 20
    var wait = true

    init() {}
    private enum Key: CodingKey { case runs, jobs, mirror, cache, storageGB, wait }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        runs = try values.decodeIfPresent(Int.self, forKey: .runs)
        jobs = try values.decodeIfPresent(Int.self, forKey: .jobs) ?? jobs
        mirror = try values.decodeIfPresent(Bool.self, forKey: .mirror) ?? mirror
        cache = try values.decodeIfPresent(Bool.self, forKey: .cache) ?? cache
        storageGB = try values.decodeIfPresent(Int.self, forKey: .storageGB) ?? storageGB
        wait = try values.decodeIfPresent(Bool.self, forKey: .wait) ?? wait
    }
}

/// What a paired Mac says about itself. Anything a later or earlier version leaves out stays empty.
struct HostReport: Decodable, Equatable, Sendable {
    struct Machine: Decodable, Equatable, Sendable {
        var chip, model, macOS, xcode, build: String?
        var cores: Int?
        var memory, memoryFree, disk, diskFree: Int64?
        var load, started: Double?
    }
    struct Active: Decodable, Equatable, Sendable { let state: String; let engine: String?; let yours: Bool }
    struct Image: Decodable, Equatable, Sendable { let name: String; let bytes: Int64; let ready: Bool }
    struct Storage: Decodable, Equatable, Sendable { let bytes: Int64; let projects: Int }
    struct Change: Decodable, Equatable, Sendable { let at: Double; let who, what: String }
    struct Run: Decodable, Equatable, Sendable {
        let scheme, engine, phase: String
        let started: Double
        let ended: Double?
        let code: Int?
        let stopped: Bool
        let passed, failed: Int
    }
    let role: String
    let options: RunnerOptions
    let environments: [String]
    let machine: Machine
    let active: [Active]
    let images: [Image]
    let storage: Storage?
    let runs: [Run]
    let app: [String: String]
    let changes: [Change]?

    private enum Key: CodingKey { case role, options, environments, machine, active, images, storage, runs, app, changes }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        role = try values.decode(String.self, forKey: .role)
        options = try values.decode(RunnerOptions.self, forKey: .options)
        environments = try values.decode([String].self, forKey: .environments)
        machine = try values.decode(Machine.self, forKey: .machine)
        active = try values.decodeIfPresent([Active].self, forKey: .active) ?? []
        images = try values.decodeIfPresent([Image].self, forKey: .images) ?? []
        storage = try values.decodeIfPresent(Storage.self, forKey: .storage)
        runs = try values.decodeIfPresent([Run].self, forKey: .runs) ?? []
        app = try values.decodeIfPresent([String: String].self, forKey: .app) ?? [:]
        changes = try values.decodeIfPresent([Change].self, forKey: .changes)
    }

    var manages: Bool { role == "admin" }
}

enum RunnerRole: String, CaseIterable {
    case viewer, tester, admin
    var name: String { rawValue.capitalized }
    var detail: String {
        switch self {
        case .viewer: "See status"
        case .tester: "See status and run tests"
        case .admin: "Run tests and change settings"
        }
    }
}

@MainActor
final class RemoteMac: ObservableObject {
    /// Nil is this Mac.
    let name: String?
    @Published private(set) var report: HostReport?
    @Published private(set) var options: RunnerOptions?
    @Published private(set) var problem = ""
    /// The last look at it failed. A change it refused leaves it connected.
    @Published private(set) var lost = false
    @Published private(set) var working = false
    @Published private(set) var changing = false
    @Published private(set) var asked = false
    /// A page made from a given report never connects.
    private let sample: Bool

    init(name: String?, report: HostReport? = nil) {
        self.name = name
        self.report = report
        sample = report != nil
        options = report?.options ?? (name == nil ? RunnerOptions() : nil)
        asked = report != nil
    }

    private struct Local: Decodable { let options: RunnerOptions }

    func refresh() async {
        guard !working, !sample else { return }
        await run([])
    }

    /// Only while its page is on show.
    func follow() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(10))
        }
    }

    var trouble: String? {
        guard asked, report == nil || !problem.isEmpty else { return nil }
        return problem.isEmpty ? "Can’t reach \(name ?? "it"). Check that Mac Build Tools is open there." : problem
    }

    func change(_ key: String, _ value: String) { act([key + "=" + value]) }
    func clear() { act(["--clear"]) }

    private func act(_ arguments: [String]) {
        guard !sample else { return }
        changing = true
        Task {
            defer { changing = false }
            // A refresh under way ends first, so an older answer never lands over this one.
            while working { try? await Task.sleep(for: .milliseconds(50)) }
            await run(arguments)
        }
    }

    private func run(_ arguments: [String]) async {
        working = true
        defer { working = false; asked = true }
        let command = ["options", "--json"] + (name.map { ["--host", $0] } ?? []) + arguments
        let result = await Task.detached(priority: .userInitiated) { Result { try RunnerDiscovery.output(command) } }.value
        defer { if arguments.isEmpty || problem.isEmpty { lost = !problem.isEmpty } }
        do {
            let data = try result.get()
            if name == nil {
                options = try JSONDecoder().decode(Local.self, from: data).options
            } else {
                let next = try JSONDecoder().decode(HostReport.self, from: data)
                if next != report { report = next }
                options = next.options
            }
            problem = ""
        } catch let error as Failure { problem = error.description }
        catch { problem = "Couldn’t read the answer. Update Mac Build Tools on both Macs." }
    }
}

extension RunnerDiscovery {
    /// The command's own output, or its message as the failure.
    static func output(_ arguments: [String]) throws -> Data {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-IB", try script().path] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // Errors are a line or two, well within the pipe.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(String(text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "Mac Build Tools runner failed. ", with: "").prefix(300)))
        }
        return data
    }
}

struct RunnerOptionRows: View {
    let options: RunnerOptions
    let enabled: Bool
    /// What is kept between runs, and how they run.
    var kept = true, work = true
    let change: (String, String) -> Void

    private func toggle(_ key: String, _ value: Bool) -> Binding<Bool> {
        Binding(get: { value }, set: { change(key, $0 ? "on" : "off") })
    }

    private func number(_ title: String, _ detail: String, _ key: String, _ value: Int, _ choices: [Int], _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Picker(title, selection: Binding(get: { value }, set: { change(key, String($0)) })) {
                    ForEach(Set(choices + [value]).sorted(), id: \.self) { Text("\($0)\(unit)").tag($0) }
                }.labelsHidden().fixedSize()
            }.padding(.vertical, 12)
            Divider()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if work {
                if let runs = options.runs {
                    number("Runs at once", "Each has its own folder. More start only while memory is free. UI tests and apps take turns.", "runs", runs, [1, 2, 3, 4, 6, 8], "")
                }
                number("Files compiled at once", "Shared by the builds running. More is faster and uses more memory.", "jobs", options.jobs, [1, 2, 4, 6, 8, 12, 16], "")
            }
            if kept {
            OptionToggle(title: "Keep a copy of projects", detail: "Runs send only changed files.", value: toggle("mirror", options.mirror))
            OptionToggle(title: "Keep builds", detail: "The next run builds only what changed. Not used in VMs.", value: toggle("cache", options.cache))
            number("Storage limit", "What was used longest ago goes first.", "storageGB", options.storageGB, [5, 10, 20, 50, 100], " GB")
            }
            if work { OptionToggle(title: "Wait for other builds", detail: "Tests start when no other Xcode build or CI job is running.", value: toggle("wait", options.wait)) }
        }.disabled(!enabled)
    }
}

/// What a paired Mac keeps, or its VMs. The same pages as this Mac's own.
struct RemotePanel: View {
    enum Part { case cache, tart }
    @StateObject private var mac: RemoteMac
    @State private var clearing = false
    private let name: String
    private let part: Part

    init(name: String, part: Part, report: HostReport? = nil) {
        self.name = name
        self.part = part
        _mac = StateObject(wrappedValue: RemoteMac(name: name, report: report))
    }

    var body: some View {
        PageScroll {
            VStack(alignment: .leading, spacing: 20) {
                if mac.report == nil && !mac.asked { ProgressView("Connecting to \(name)…").controlSize(.small) }
                if let trouble = mac.trouble { Text(trouble).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                if let report = mac.report { if part == .cache { kept(report) } else { machines(report) } }
            }
        }
        .task { await mac.follow() }
        .alert("Clean up \(name)?", isPresented: $clearing) {
            Button("Cancel", role: .cancel) {}
            Button("Clean Up", role: .destructive) { mac.clear() }
        } message: {
            Text("This deletes the project copies and compiled code kept there for every paired Mac. The next run of each project sends and builds everything.")
        }
    }

    private func row(_ title: String, _ value: String) -> some View { FactRow(title: title, value: value) }
    private func rights(_ report: HostReport) -> some View { RightsNote(name: name, report: report) }

    // MARK: Build Cache

    @ViewBuilder private func kept(_ report: HostReport) -> some View {
        let options = mac.options ?? report.options, bytes = report.storage?.bytes ?? 0, count = report.storage?.projects ?? 0
        CacheTotal(bytes: bytes, detail: count == 0 ? "Nothing is kept yet" : "Kept for \(count) project\(count == 1 ? "" : "s"), so the next run sends and builds less") {
            Button("Clean Up…") { clearing = true }.disabled(!report.manages || mac.changing || count == 0)
        }
        BarRow(title: "Project copies and code", value: short(bytes, of: options.storageGB), part: Double(bytes) / Double(max(options.storageGB, 1) << 30))
        VStack(alignment: .leading, spacing: 0) {
            RunnerOptionRows(options: options, enabled: report.manages && !mac.changing, work: false, change: mac.change)
            rights(report)
        }
    }

    // MARK: Tart VM

    @ViewBuilder private func machines(_ report: HostReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionToggle(title: "Test in a Tart VM", detail: "Each test gets a new VM, deleted afterwards.",
                         value: Binding(get: { report.environments.contains("tart") }, set: { mac.change("tart", $0 ? "on" : "off") }))
                .disabled(!report.manages || mac.changing || report.environments == ["tart"])
            ForEach(report.images, id: \.name) { row("\($0.name) image", $0.ready ? short($0.bytes) : "Not set up") }
            if report.images.isEmpty { Text("No VM images there.").foregroundStyle(.secondary).padding(.vertical, 12) }
            rights(report)
        }
    }
}

struct FactRow: View {
    let title: String
    let value: String
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 12)
                Text(value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.padding(.vertical, 9).accessibilityElement(children: .combine)
            Divider()
        }
    }
}

struct RightsNote: View {
    let name: String
    let report: HostReport
    var body: some View {
        if !report.manages {
            Text("You’re a \(RunnerRole(rawValue: report.role)?.name ?? report.role) on \(name). To change this, ask for the Admin role. It’s set there, in Mac Build Tools’ Settings.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.vertical, 12)
        }
    }
}

/// How a paired Mac runs what is sent to it, from Settings.
struct RemoteOptions: View {
    @StateObject private var mac: RemoteMac
    @Environment(\.dismiss) private var dismiss
    private let name: String

    init(name: String, report: HostReport? = nil) {
        self.name = name
        _mac = StateObject(wrappedValue: RemoteMac(name: name, report: report))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).font(.title3.weight(.semibold)).padding([.horizontal, .top], 20).padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if mac.report == nil && !mac.asked { ProgressView("Connecting…").controlSize(.small) }
                    if let trouble = mac.trouble { Text(trouble).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.bottom, 12) }
                    if let report = mac.report {
                        HStack(spacing: 12) {
                            used("Memory", free: report.machine.memoryFree, of: report.machine.memory)
                            used("Disk", free: report.machine.diskFree, of: report.machine.disk)
                        }.padding(.bottom, 8)
                        options(report)
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(14)
        }.frame(width: 460, height: 560).task { await mac.follow() }
    }

    private func row(_ title: String, _ value: String) -> some View { FactRow(title: title, value: value) }
    private func rights(_ report: HostReport) -> some View { RightsNote(name: name, report: report) }

    private func used(_ title: String, free: Int64?, of total: Int64?) -> Meter {
        let all = total ?? 0, used = max(all - (free ?? 0), 0)
        return Meter(title: title, value: "\(used >> 30) of \(all >> 30) GB", part: Double(used) / Double(max(all, 1)))
    }

    @ViewBuilder private func options(_ report: HostReport) -> some View {
        RunnerOptionRows(options: mac.options ?? report.options, enabled: report.manages && !mac.changing, kept: false, change: mac.change)
        if let display = report.app["display"] {
            HStack {
                Text("Sleep").fontWeight(.medium)
                Spacer()
                Picker("Sleep", selection: Binding(get: { display }, set: { mac.change("display", $0) })) {
                    ForEach(DisplayPolicy.allCases, id: \.self) { Text($0.short).tag($0.key) }
                }.labelsHidden().fixedSize()
            }.padding(.vertical, 12).disabled(!report.manages || mac.changing)
            Divider()
        }
        rights(report)
        SectionTitle("About").padding(.top, 18)
        if let chip = report.machine.chip { row("Chip", chip) }
        if let system = report.machine.macOS { row("macOS", system) }
        if let xcode = report.machine.xcode, !xcode.isEmpty { row("Xcode", xcode) }
        if let load = report.machine.load { row("Load", load.formatted(.number.precision(.fractionLength(1))) + (report.machine.cores.map { " on \($0) cores" } ?? "")) }
        if let version = report.app["version"] { row("Mac Build Tools", version) }
        if let updates = report.app["updates"], updates != "off" {
            HStack(spacing: 8) {
                Text(updates == "on" ? "Checks for updates every hour" : updates).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button("Update Now") { mac.change("update", "on") }
                    .disabled(!report.manages || mac.changing || ["Checking", "Downloading", "Installing"].contains { updates.hasPrefix($0) })
            }.padding(.vertical, 9)
            Divider()
        }
        if let login = report.app["login"] { row("Opens at login", login == "on" ? "Yes" : "No") }
        if let started = report.machine.started, started > 0 {
            row("On since", Date(timeIntervalSince1970: started).formatted(date: .abbreviated, time: .shortened))
        }
        if let changes = report.changes, !changes.isEmpty {
            SectionTitle("Recent changes").padding(.top, 18)
            ForEach(changes, id: \.at) { change in
                row(change.what, "\(change.who) · \(Date(timeIntervalSince1970: change.at).formatted(.relative(presentation: .numeric, unitsStyle: .narrow)))")
            }
        }
    }
}

extension DisplayPolicy {
    /// The name paired Macs use.
    var key: String {
        switch self {
        case .system: "system"
        case .computer: "computer"
        case .display: "display"
        case .dim: "dim"
        }
    }
    var short: String {
        switch self {
        case .system: "System settings"
        case .computer: "Keep Mac awake"
        case .display: "Keep display awake"
        case .dim: "Awake and dimmed"
        }
    }
}
