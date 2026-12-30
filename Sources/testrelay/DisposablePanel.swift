import SwiftUI

struct ClonePaths {
    let file: URL
    let home: URL

    init(base: URL = RunnerLocations.file.deletingLastPathComponent(),
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        file = base.appendingPathComponent("mirror-mac.json")
        self.home = home.resolvingSymlinksInPath()
    }

    func read() throws -> [String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
    }

    func adding(_ urls: [URL], to paths: [String]) throws -> [String] {
        var selection = paths
        let prefix = home.path + "/"
        let state = file.deletingLastPathComponent().path
        for url in urls {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix), path == url.resolvingSymlinksInPath().path,
                  path != state, !state.hasPrefix(path + "/"), !path.hasPrefix(state + "/") else {
                throw Failure("Choose files inside your home folder, outside TestRelay’s private settings.")
            }
            let name = String(path.dropFirst(prefix.count))
            guard !selection.contains(name) else { continue }
            guard !selection.contains(where: { $0.hasPrefix(name + "/") || name.hasPrefix($0 + "/") }) else {
                throw Failure("Choose either a folder or its contents.")
            }
            selection.append(name)
        }
        return selection
    }

    func save(_ selection: [String], replacing original: [String]) throws {
        guard try read() == original else { throw Failure("The list changed. Reopen this environment to reload it.") }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(selection).write(to: file, options: .atomic)
    }
}

struct DisposablePanel: View {
    @Binding var copying: Bool
    let editing: Bool
    @State private var overrides: [String: String] = [:]
    @StateObject private var check = Console()
    @State private var paths: [String] = []
    @State private var problem = ""
    @State private var didCheck = false
    @State private var hover = false

    private var store: ClonePaths { ClonePaths() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Disposable Locations").font(.title3.bold())
                    Text("Each test gets a private session. Only the session is deleted afterward.")
                        .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button { choose() } label: { Label("Add Location…", systemImage: "plus") }.disabled(copying)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !paths.isEmpty {
                        section("Additional locations", detail: "Cloned")
                        ForEach(paths, id: \.self) { path in
                            HStack {
                                Image(systemName: "doc.on.doc").foregroundStyle(.indigo)
                                Text("~/" + path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                Spacer()
                                Button { update { paths.filter { $0 != path } } } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                }.buttonStyle(.plain).help("Remove from this list only").disabled(copying)
                            }.padding(.horizontal, 10)
                        }
                    }
                    ForEach(RunnerLocations.groups.indices, id: \.self) { index in
                        let group = RunnerLocations.groups[index]
                        let entries = group.1.filter { !["results", "xcode"].contains($0.id) }
                        if !entries.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                section(index == 0 ? "Session folders" : group.0, detail: "Created fresh")
                                VStack(spacing: 0) {
                                    ForEach(entries) { item in
                                        if item.id != entries.first?.id { Divider() }
                                        row(item.label, path: RunnerLocations.localPath(item, overrides), custom: overrides[item.id] != nil)
                                    }
                                }.padding(.horizontal, 12).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 10))
                            }
                        }
                    }
                    Label("iOS tests use a new simulator that is deleted after the run.", systemImage: "iphone")
                        .font(.callout).foregroundStyle(.secondary)
                    section("Outside the session", detail: "Kept")
                    ForEach(RunnerLocations.groups.flatMap(\.1).filter { ["xcode", "results"].contains($0.id) }) { item in
                        row(item.label, path: overrides[item.id] ?? item.fallback, custom: overrides[item.id] != nil)
                    }
                }.padding(.horizontal, 4).padding(.trailing, 8).padding(.vertical, 5)
            }
            .frame(minHeight: 105, idealHeight: 210, maxHeight: .infinity)
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(hover ? Color.accentColor : .clear, lineWidth: 2))
            .dropDestination(for: URL.self) { items, _ in
                guard !copying, items.allSatisfy(\.isFileURL) else { return false }
                update { try store.adding(items, to: paths) }
                return problem.isEmpty
            } isTargeted: { hover = $0 }
            HStack(spacing: 10) {
                if copying {
                    ProgressView().controlSize(.small)
                    Text("Checking disposable locations…")
                } else if !problem.isEmpty {
                    Text(problem).foregroundStyle(.red).textSelection(.enabled).lineLimit(3).help(problem)
                } else if didCheck && check.passed == true {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(check.text.split(separator: "\n").last.map(String.init) ?? "Locations verified.")
                } else {
                    Text("Drop a file or folder here to clone it for each local test.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Test Isolation") {
                    problem = ""
                    didCheck = true
                    check.start(["locations", "--check"], cwd: .temporaryDirectory)
                    copying = check.running
                    if !copying { problem = check.text }
                }.buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(copying)
            }.font(.callout)
        }
        .onAppear { reload() }
        .onChange(of: editing) { if !editing { reload() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !copying && !editing { reload() }
        }
        .onChange(of: check.running) {
            copying = check.running
            if !copying && check.passed == false {
                problem = check.text.split(separator: "\n").last.map(String.init) ?? "Location check failed."
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            check.shutdown()
        }
    }

    private func section(_ title: String, detail: String) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ label: String, path: String, custom: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: custom ? "folder.badge.gearshape" : "folder")
                .foregroundStyle(custom ? Color.indigo : .blue).frame(width: 18)
            Text(label).frame(width: 148, alignment: .leading)
            Text(path).font(.callout).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(custom ? .primary : .secondary)
                .textSelection(.enabled).help(path)
            Spacer(minLength: 0)
        }.frame(height: 31)
    }

    private func reload() {
        do {
            let next = try RunnerLocations.read()
            let selected = try store.read()
            if next != overrides || selected != paths { didCheck = false }
            paths = selected
            overrides = next
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.directoryURL = store.home
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = "Add"
        if panel.runModal() == .OK { update { try store.adding(panel.urls, to: paths) } }
    }

    private func update(_ change: () throws -> [String]) {
        didCheck = false
        do {
            let next = try change()
            try store.save(next, replacing: paths)
            paths = next
            problem = ""
        } catch { problem = String(describing: error) }
    }
}
