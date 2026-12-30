import SwiftUI

struct MirrorPaths {
    let file: URL
    let home: URL

    init(engine: RelayDestination, base: URL = RunnerLocations.file.deletingLastPathComponent(),
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        file = base.appendingPathComponent("mirror-\(engine.rawValue).json")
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

struct MirrorPanel: View {
    let engine: RelayDestination
    @Binding var copying: Bool
    let ready: Bool
    @StateObject private var check = Console()
    @State private var paths: [String] = []
    @State private var problem = ""
    @State private var didCheck = false
    @State private var hover = false

    private var store: MirrorPaths { MirrorPaths(engine: engine) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Files to mirror").font(.headline)
                    Text("Local tests get a private copy at the same path in their home folder.")
                        .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button { choose() } label: { Label("Add…", systemImage: "plus") }.disabled(copying)
            }
            Group {
                if paths.isEmpty {
                    Button(action: choose) {
                        VStack(spacing: 8) {
                            Image(systemName: "folder.badge.plus").font(.system(size: 27)).foregroundStyle(.blue)
                            Text("Drop files or folders here").font(.headline)
                            Text("or click to browse your home folder").foregroundStyle(.secondary).font(.callout)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
                    }.buttonStyle(.plain)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(paths, id: \.self) { path in
                                HStack(spacing: 10) {
                                    let url = store.home.appendingPathComponent(path)
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 26, height: 26)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1)
                                        Text("~/" + path).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    }.help(url.path)
                                    Spacer()
                                    Button { update { paths.filter { $0 != path } } } label: {
                                        Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                    }.buttonStyle(.plain).help("Remove from this list only")
                                }.padding(.horizontal, 14).padding(.vertical, 9)
                                if path != paths.last { Divider().padding(.leading, 50) }
                            }
                        }
                    }
                }
            }
            .disabled(copying)
            .frame(maxWidth: .infinity, minHeight: 110, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(hover ? Color.accentColor : .secondary.opacity(0.25),
                        style: StrokeStyle(lineWidth: hover ? 2 : 1, dash: paths.isEmpty ? [5,4] : [])))
            .dropDestination(for: URL.self) { items, _ in
                guard !copying, items.allSatisfy(\.isFileURL) else { return false }
                update { try store.adding(items, to: paths) }
                return problem.isEmpty
            } isTargeted: { hover = $0 }
            HStack(spacing: 10) {
                if copying {
                    ProgressView().controlSize(.small)
                    Text(engine == .tart ? "Testing in a fresh VM…" : "Testing in a temporary folder…")
                } else if !problem.isEmpty {
                    Text(problem).foregroundStyle(.red).textSelection(.enabled).lineLimit(3).help(problem)
                } else if didCheck && check.passed == true {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(check.text.split(separator: "\n").last.map(String.init) ?? "Copy verified.")
                } else {
                    Text(engine == .tart ? "Test Copy starts a temporary VM, then deletes it." : "Test Copy removes the temporary files when it finishes.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Test Copy") {
                    problem = ""
                    didCheck = true
                    check.start(["vm", "test-copy", engine.rawValue], cwd: .temporaryDirectory)
                    copying = check.running
                    if !copying { problem = check.text }
                }.buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!ready || paths.isEmpty || copying)
            }.font(.callout)
        }
        .onAppear {
            do { paths = try store.read() } catch { problem = error.localizedDescription }
        }
        .onChange(of: check.running) {
            copying = check.running
            if !copying && check.passed == false {
                problem = check.text.split(separator: "\n").last.map(String.init) ?? "Test copy failed."
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            check.shutdown()
        }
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
