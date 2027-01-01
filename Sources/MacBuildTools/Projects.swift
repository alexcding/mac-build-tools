import AppKit
import SwiftUI

/// A repository whose tests or apps go to another Mac, with all its worktrees, and its newest run.
struct SentProject: Identifiable, Equatable {
    let id: String
    let name: String
    let path: String
    let tests: Bool
    let apps: Bool
    let run: TestRun?
    let live: Bool
    /// Every run of it that is going, the newest first.
    var going: [TestRun] = []

    /// By name, so nothing moves while someone reads the list.
    @MainActor static func list(_ macs: PairedMacs, _ store: RunStore) -> [Self] {
        macs.work.projects.map { key, item in
            let runs = store.runs.filter { $0.repository == key && $0.sender == nil }
            let going = runs.filter { store.live.contains($0.id) }
            return Self(id: key, name: item.name, path: item.path, tests: item.tests ?? true, apps: item.apps ?? true,
                        run: going.first(where: \.isApp) ?? going.first ?? runs.first, live: !going.isEmpty, going: going)
        }.sorted { ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id) }
    }

    func line(_ now: Date = Date()) -> String { run.map { $0.line(alive: live, now: now) } ?? "Nothing run yet" }
}

extension TestRun {
    func symbol(alive: Bool) -> String {
        switch outcome(alive: alive) {
        case .running: isApp ? "macwindow" : "arrow.triangle.2.circlepath"
        case .passed: isApp ? "macwindow" : "checkmark.circle"
        case .failed: "exclamationmark.circle"
        case .stopped: isApp ? "macwindow" : "stop.circle"
        }
    }

    func color(alive: Bool) -> Color {
        switch outcome(alive: alive) {
        case .running: .accentColor
        case .passed: isApp ? .secondary : .ready
        case .failed: .red
        case .stopped: .secondary
        }
    }
}

extension PairedMacs {
    /// What the switch does, in the person's words.
    var explanation: String {
        guard let name = used?.id else { return "" }
        guard on else { return "Off. Claude and Codex run tests and open apps on this Mac, as if this app weren’t here." }
        let what = work.tests && work.apps ? "runs tests or opens an app" : work.tests ? "runs tests" : "opens an app"
        return "When Claude or Codex \(what), it happens on \(name). This Mac stays free."
    }

    var kinds: String {
        guard on else { return "Off" }
        return work.tests && work.apps ? "Tests and apps" : work.tests ? "Tests" : "Apps"
    }
}

/// The Mac that takes the heavy work, on one row with its switch.
struct UseRow: View {
    @ObservedObject var macs: PairedMacs
    let add: () -> Void
    let hook: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let used = macs.used {
                HStack(spacing: 9) {
                    Image(systemName: "macmini").foregroundStyle(.secondary).frame(width: 18)
                    Menu { choices(used) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text("Use \(used.id)").fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                            Text(macs.kinds).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).accessibilityLabel("Use \(used.id), \(macs.kinds)")
                        .help("Choose the Mac, and what runs there")
                    Toggle("Use \(used.id)", isOn: Binding(get: { macs.on }, set: { macs.use($0 ? used.id : nil) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.regular).disabled(macs.changing)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                Text(macs.problem.isEmpty ? macs.explanation : macs.problem).font(.system(size: 11.5))
                    .foregroundStyle(macs.problem.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func choices(_ used: PairedMacs.Mac) -> some View {
        ForEach(macs.macs) { mac in
            Toggle(mac.id, isOn: Binding(get: { mac.id == used.id }, set: { _ in if mac.id != used.id || !macs.on { macs.use(mac.id) } }))
        }
        Button("Add a Mac…", action: add)
        Divider()
        Toggle("Tests", isOn: Binding(get: { macs.on && macs.work.tests }, set: { kind("tests", $0, used) }))
        Toggle("Apps", isOn: Binding(get: { macs.on && macs.work.apps }, set: { kind("apps", $0, used) }))
        Divider()
        Button("Show Hook Changes…", action: hook)
        Text("On in Claude and Codex while the switch is on.")
    }

    /// Checking one while the switch is off turns it on for that one alone.
    private func kind(_ name: String, _ on: Bool, _ used: PairedMacs.Mac) {
        if macs.on { macs.allow(name, on) } else if on { macs.use(used.id, only: name) }
    }
}

/// One project: its open app, its test while it runs, or what came of the last one.
struct ProjectPage: View {
    let project: SentProject
    @ObservedObject var macs: PairedMacs
    @ObservedObject var store: RunStore
    let runner: NetworkRunner
    @State private var chosen: String?
    @State private var stopping: String?
    @State private var removing = false
    @ObservedObject var focus: AppFocus
    private var showing: Bool { run.map { $0.id == focus.showing } ?? false }
    /// What the other Mac says of itself, when it is given.
    var report: HostReport?

    private var run: TestRun? { project.going.first { $0.id == focus.showing } ?? project.going.first { $0.id == chosen } ?? project.run }
    private var name: String { run?.host ?? macs.used?.id ?? "the other Mac" }

    private var detail: String {
        guard let run else { return "Tests and apps of this project run on \(name)" }
        if project.live {
            if run.isApp { return run.phase == "Open" ? "Open on \(name)" + (showing ? ", live" : "") : "Opening on \(name)" }
            return "Testing on \(name)"
        }
        guard let ended = run.ended else { return "Stopped before it ended" }
        let day = Calendar.current.isDateInToday(ended) ? "at " + ended.formatted(date: .omitted, time: .shortened) : ended.formatted(date: .abbreviated, time: .shortened)
        if run.isApp { return "\(run.outcome(alive: false) == .failed ? "Ended" : "Closed") on \(name) \(day)" }
        return "Tested on \(name) \(day), took \(Duration.seconds(ended.timeIntervalSince(run.started)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let run, focus.alone { AppBar(run: run, focus: focus) { halt(run) } } else {
                PageHeader(title: project.name, detail: detail) {
                    if project.going.count > 1 {
                        Picker("Running", selection: Binding(get: { run?.id }, set: { chosen = $0; focus.showing = nil })) {
                            ForEach(project.going) { Text(($0.isApp ? "App, " : "Tests, ") + $0.branch).tag(Optional($0.id)) }
                        }.labelsHidden().fixedSize().help("What is running of this project")
                    }
                    if let run { buttons(run) }
                    ToolGroup {
                        if showing { FocusButton(focus: focus) }
                        more
                    }
                    if run?.isApp == true { DetailsButton() }
                }
            }
            if let problem = macs.problems[project.id] {
                Text(problem).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 26).padding(.top, 14)
            }
            if let run {
                if run.isApp { AppPage(run: run, store: store, focus: focus, report: report).id(run.id) } else { RunBody(run: run, store: store).id(run.id) }
            } else {
                Text("The next test or app from Claude or Codex shows here.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .alert("Remove \(project.name)?", isPresented: $removing) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { macs.remove(project.id) }
        } message: {
            Text("This deletes its results here and its copy and builds on the other Mac. Your repository and its branches stay as they are. It comes back by itself if an agent runs it again.")
        }
    }

    private func halt(_ run: TestRun) {
        stopping = run.id
        store.stop(run, runner)
    }

    @ViewBuilder private func buttons(_ run: TestRun) -> some View {
        if project.live {
            if run.isApp, run.phase == "Open", showing {
                Button { focus.showing = nil } label: { Label("Hide App", systemImage: "chevron.left") }
            }
            Button { halt(run) } label: { Label(stopping == run.id ? "Stopping…" : "Stop", systemImage: "stop.fill") }.disabled(stopping == run.id)
        } else {
            if let result = run.result, FileManager.default.fileExists(atPath: result) {
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: result)) } label: { Label("Show Log", systemImage: "list.bullet") }
                    .help("Open the full result in Xcode")
            }
            Button { macs.again(run) } label: { Label(run.isApp ? "Open Again" : "Test Again", systemImage: "play.fill") }
                .disabled(run.again == nil || macs.starting.contains(project.id))
                .help(run.again == nil ? "Its folder is no longer there" : "Uses the files as they are now")
        }
    }

    private var more: some View {
        Menu {
            Toggle("Run tests on \(macs.used?.id ?? name)", isOn: Binding(get: { project.tests }, set: { macs.allow("tests", $0, project: project.id) }))
            Toggle("Open apps on \(macs.used?.id ?? name)", isOn: Binding(get: { project.apps }, set: { macs.allow("apps", $0, project: project.id) }))
            Divider()
            Button("Remove Project…") { removing = true }.disabled(project.live)
        } label: { ToolSymbol(name: "ellipsis") }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize().disabled(macs.changing).accessibilityLabel("More for \(project.name)")
    }
}

/// The window before any project is in it.
struct HomePage: View {
    @ObservedObject var macs: PairedMacs
    @ObservedObject var runner: NetworkRunner
    let add: () -> Void
    let settings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let name = macs.used?.id {
                PageHeader(title: macs.on ? "\(name) is ready" : "\(name) is paired", detail: macs.on ? "Paired with this Mac" : "Turn on Use \(name) to begin") {}
                story(title: "Your agents work here. The heavy part runs on \(name).",
                      text: "Tests and open apps use a lot of memory and take over your screen. Mac Build Tools sends them to \(name) and shows you the result here.",
                      steps: [("Work as usual", "Ask Claude or Codex to run tests or open your app."),
                              ("\(name) does it", "Your project is copied there, built, then tested or opened."),
                              ("See it here", "Use the open app from this window, or read which tests failed.")],
                      foot: "Pressing Run in Xcode still runs on this Mac.") {}
            } else if !runner.clients.isEmpty {
                PageHeader(title: "Accepting work", detail: "From " + runner.clients.map(\.name).formatted()) {}
                story(title: "This Mac does the heavy part.", text: "Tests and apps sent from your other Macs are built and run here. What is going on shows in the list on the left.",
                      steps: [], foot: "Choose who can use this Mac in Settings.") { Button("Open Settings", action: settings).controlSize(.large) }
            } else {
                PageHeader(title: "Welcome", detail: "Two Macs, one for you and one for the heavy work") {}
                story(title: "Let another Mac run the tests and apps.",
                      text: "Claude and Codex keep working on this Mac. The tests they run and the apps they open use the other one, and you see them here.",
                      steps: [("On the other Mac", "Open Mac Build Tools, choose Settings, then Invite a Mac."), ("On this Mac", "Choose Add a Mac and paste the invitation.")],
                      foot: "Is this the Mac that should do the work? Invite the other one from Settings.") {
                    HStack(spacing: 10) {
                        Button("Add a Mac…", action: add).buttonStyle(.borderedProminent)
                        Button("Open Settings", action: settings)
                    }.controlSize(.large)
                }
            }
        }
    }

    private func story(title: String, text: String, steps: [(String, String)], foot: String, @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 24, weight: .bold)).fixedSize(horizontal: false, vertical: true)
            Text(text).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            VStack(alignment: .leading, spacing: 16) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: 13) {
                        Text("\(index + 1)").font(.system(size: 12, weight: .semibold)).frame(width: 24, height: 24).background(.primary.opacity(0.07), in: .circle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.0).fontWeight(.semibold)
                            Text(step.1).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }.accessibilityElement(children: .combine)
                }
            }.padding(.top, steps.isEmpty ? 0 : 26)
            actions().padding(.top, 24)
            Text(foot).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 20)
        }.frame(maxWidth: 480, alignment: .leading).padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
