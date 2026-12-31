import SwiftUI

/// What every Mac has, this one and a paired one alike.
enum MacTab: CaseIterable, Hashable {
    case projects, cache, tart
    var label: String {
        switch self {
        case .projects: "Projects"
        case .cache: "Build Cache"
        case .tart: "Tart VM"
        }
    }
}

struct MacTabs: View {
    let selected: MacTab
    let choose: (MacTab) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(MacTab.allCases, id: \.self) { tab in
                Button { choose(tab) } label: {
                    Text(tab.label).fontWeight(tab == selected ? .semibold : .regular).padding(.horizontal, 14).frame(height: 26)
                        .background {
                            if tab == selected {
                                RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlColor)).background(Color.page, in: .rect(cornerRadius: 6))
                                    .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
                            }
                        }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(tab == selected ? .isSelected : [])
            }
        }
        .padding(2).background(.primary.opacity(0.09), in: .rect(cornerRadius: 8))
        .padding(.horizontal, 26).padding(.top, 14).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A used amount over its bar.
struct Meter: View {
    let title: String
    let value: String
    let part: Double

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(value).fontWeight(.semibold).monospacedDigit()
            }.font(.system(size: 12)).lineLimit(1)
            UsageBar(part: part)
        }
        .padding(.horizontal, 14).padding(.vertical, 12).background(.primary.opacity(0.04), in: .rect(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

struct UsageBar: View {
    let part: Double
    var body: some View {
        GeometryReader { box in
            Capsule().fill(.primary.opacity(0.1))
            Capsule().fill(part > 0.9 ? Color.orange : .accentColor).frame(width: box.size.width * min(max(part, 0), 1))
        }.frame(height: 6).accessibilityHidden(true)
    }
}

/// A figure on a line of its own, with a bar between its name and its value.
struct BarRow: View {
    let title: String
    let value: String
    let part: Double
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text(title).fontWeight(.medium).frame(width: 150, alignment: .leading)
                UsageBar(part: part)
                Text(value).monospacedDigit().frame(width: 96, alignment: .trailing)
            }.lineLimit(1).frame(height: 44).accessibilityElement(children: .combine)
            Divider()
        }
    }
}

/// How much is kept, large, with what can be done about it.
struct CacheTotal<Actions: View>: View {
    let bytes: Int64
    let detail: String
    @ViewBuilder let actions: Actions
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(short(bytes)).font(.system(size: 30, weight: .bold))
                Text(detail).foregroundStyle(.secondary).lineLimit(1)
            }.accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            HStack(spacing: 10) { actions }.controlSize(.large).fixedSize()
        }
    }
}

/// Hundredths of a gigabyte say nothing on a large disk.
func short(_ bytes: Int64?) -> String {
    let bytes = bytes ?? 0
    return bytes >= 10 << 30 ? "\(bytes >> 30) GB" : bytes.formatted(.byteCount(style: .memory))
}

func short(_ bytes: Int64, of gigabytes: Int) -> String {
    (Double(bytes) / Double(1 << 30)).formatted(.number.precision(.fractionLength(0...1))) + " of \(gigabytes) GB"
}

/// The projects of this Mac on one Mac's page: run there, or with no server opened here.
struct ProjectLanes: View {
    let server: String?
    @ObservedObject var projects: RemoteProjects
    @ObservedObject var store: RunStore
    let runner: NetworkRunner
    let open: (TestRun) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let server {
                ForEach(projects.others(store.running, on: server, beside: projects.projects)) { run in
                    RunningCard(run: run, runner: runner, expected: store.expected(run)) { open(run) }.padding(.bottom, 12)
                }
            }
            ForEach(projects.projects) { lane($0) }
            if projects.projects.isEmpty {
                Text("No projects yet. Add one to \(server.map { "run it on \($0)" } ?? "see its runs here").").foregroundStyle(.secondary).padding(.vertical, 10)
            }
            Button(action: projects.add) { Label("Add Project", systemImage: "plus") }.controlSize(.large).padding(.top, 14)
        }.onAppear { projects.refresh() }
    }

    private func change(_ project: RemoteProject, _ edit: (inout RemoteProject) -> Void) {
        var next = project
        edit(&next)
        projects.update(next)
    }

    private func lane(_ project: RemoteProject) -> some View {
        let place = projects.place(project)
        let running = store.running.first { $0.host == server && $0.path == place }
        let last = running ?? store.runs.first { $0.host == server && $0.path == place }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(project.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle).help(project.path)
                    choices(project, place)
                }.frame(width: 180, alignment: .leading)
                if let last {
                    Button { open(last) } label: { status(last, alive: running != nil) }.buttonStyle(.plain)
                } else {
                    Text(FileManager.default.fileExists(atPath: project.path) || projects.choices[project.path] != nil ? "Not run yet" : "Moved or deleted").foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) { buttons(project, place, running) }.controlSize(.large).fixedSize()
            }.frame(minHeight: 58)
            if server != nil, let problem = projects.problems[project.id] {
                Text(problem).font(.callout).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
            }
            Divider()
        }
    }

    @ViewBuilder private func buttons(_ project: RemoteProject, _ place: String, _ running: TestRun?) -> some View {
        if let running {
            Button { running.stop(runner) } label: { Label("Stop", systemImage: "stop.fill") }
            Button { open(running) } label: { Label(running.isApp ? "Show Window" : "Watch", systemImage: "macwindow") }.buttonStyle(.borderedProminent)
        } else if let server {
            Group {
                Button { projects.start(project, action: .test, server: server, runner: runner) } label: { Label("Test", systemImage: "checkmark") }
                Button { projects.start(project, action: .run, server: server, runner: runner) } label: { Label("Run", systemImage: "play.fill") }
            }.disabled(projects.waits(project, store.running))
        } else {
            Button("Open in Xcode") { NSWorkspace.shared.open(URL(fileURLWithPath: place)) }
        }
    }

    /// The branch, and behind it everything else chosen for the project.
    private func choices(_ project: RemoteProject, _ place: String) -> some View {
        let offered = projects.choices[project.path], scheme = projects.scheme(project)
        let places = offered?.places ?? [.init(path: project.path, branch: "Main checkout")]
        return Menu {
            Picker("Branch", selection: Binding(get: { place }, set: { path in change(project) { $0.worktree = path == project.path ? nil : path } })) {
                ForEach(places) { Text($0.branch).tag($0.path) }
            }.pickerStyle(.inline)
            Picker("Scheme", selection: Binding(get: { scheme }, set: { name in change(project) { $0.scheme = name } })) {
                ForEach(offered?.schemes ?? [scheme], id: \.self) { Text($0).tag($0) }
            }.pickerStyle(.inline)
            Divider()
            if let server {
                Toggle("Show in Xcode", isOn: Binding(get: { project.inXcode && project.server == server }, set: { on in
                    change(project) { $0.inXcode = on; $0.server = server }
                }))
                Button("Open in Xcode") { NSWorkspace.shared.open(URL(fileURLWithPath: place)) }
            }
            Button("Remove from List") { projects.remove(project) }
        } label: {
            HStack(spacing: 3) {
                Text(places.first { $0.path == place }?.branch ?? "Main checkout").lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).accessibilityHidden(true)
            }
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
        .frame(maxWidth: 180, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        .help("Choose the branch and scheme").accessibilityLabel("Branch and scheme of \(project.name)")
    }

    private func status(_ run: TestRun, alive: Bool) -> some View {
        let outcome = run.outcome(alive: alive)
        return HStack(spacing: 7) {
            Dot(color: outcome == .running ? (run.phase == "Open" ? .ready : .accentColor) : outcome == .passed ? .ready : outcome == .failed ? .red : .secondary)
            Text(run.summary(alive: alive))
            if alive { Text(run.started, style: .timer).monospacedDigit() } else { Text(run.started, format: .relative(presentation: .named)) }
        }.foregroundStyle(.secondary).lineLimit(1).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}
