import UniformTypeIdentifiers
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
                throw Failure("Choose files inside your home folder, outside Mac Build Tools’s private settings.")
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
    var sharing = false
    var file = RunnerLocations.file
    @State private var overrides: [String: String] = [:]
    @StateObject private var check = Console()
    @State private var paths: [String] = []
    @State private var problem = ""
    @State private var didCheck = false
    @State private var hover = false
    @State private var query = ""
    @State private var removing: RunnerLocations.Entry?
    @State private var reset = false
    @State private var previous: [String: String]?
    @State private var previousClones: [String]?
    @State private var message = ""

    private var store: ClonePaths { ClonePaths(base: file.deletingLastPathComponent()) }
    private var removed: [RunnerLocations.Entry] {
        RunnerLocations.entries.filter { overrides[$0.id] == RunnerLocations.removed }
    }

    private func matches(_ text: String) -> Bool {
        query.isEmpty || text.localizedCaseInsensitiveContains(query)
    }

    private var sections: [(title: String, rows: [RunnerLocations.Entry])] {
        var sections = RunnerLocations.groups.map { group in
            (group.0 == "On the test host" ? "Temporary test folders" : group.0, group.1.filter { !$0.kept })
        }
        sections.append(("Outside the test run", RunnerLocations.entries.filter(\.kept)))
        return sections.compactMap { title, entries in
            let rows = entries.filter { item in
                overrides[item.id] != RunnerLocations.removed
                    && matches(title + " " + item.label + " " + RunnerLocations.localPath(item, overrides))
            }
            return rows.isEmpty ? nil : (title, rows)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a location", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                }
            }.padding(7).background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 8))
            Menu("Restore") {
                ForEach(removed) { item in
                    Button(item.label) { save(item, path: nil) }
                }
                if !removed.isEmpty { Divider() }
                Button("Restore All Defaults…") { reset = true }
            }.fixedSize().disabled(overrides.isEmpty || copying)
            Button { chooseClone() } label: { Label("Add Location…", systemImage: "plus") }
                .disabled(copying)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Disposable Locations").font(.title3.bold())
                Text(sharing ? "Local changes apply to the next run. Restart sharing to update remote tests."
                     : "Each test gets private folders. Editing or removing a location leaves your files intact.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            controls
            ScrollView {
                let clones = paths.filter { matches("Additional locations ~/" + $0) }
                let groups = sections
                VStack(alignment: .leading, spacing: 16) {
                    if !clones.isEmpty {
                        group("Additional locations", detail: "Cloned") {
                            ForEach(clones, id: \.self) { path in
                                if path != clones.first { Divider() }
                                row((path as NSString).lastPathComponent, path: "~/" + path, icon: "doc.on.doc",
                                    custom: true, edit: { chooseClone(replacing: path) },
                                    remove: { update(paths.filter { $0 != path }, message: "Stopped cloning " + (path as NSString).lastPathComponent) })
                            }
                        }
                    }
                    ForEach(groups, id: \.title) { section in
                        group(section.title, detail: section.rows.first?.kept == true ? "Kept" : "Created fresh") {
                            ForEach(section.rows) { item in
                                if item.id != section.rows.first?.id { Divider() }
                                row(item.label, path: RunnerLocations.localPath(item, overrides),
                                    icon: item.id == "xcode" ? "hammer" : "folder",
                                    custom: overrides[item.id] != nil, edit: { choose(item) },
                                    remove: { removing = item })
                                .contextMenu {
                                    Button("Choose…") { choose(item) }
                                    if overrides[item.id] != nil { Button("Use Default") { save(item, path: nil) } }
                                    Button("Remove from List…") { removing = item }
                                }
                            }
                        }
                    }
                    if clones.isEmpty && groups.isEmpty {
                        VStack(spacing: 8) {
                            Text(!query.isEmpty ? "No matching locations" : "No locations listed").font(.headline)
                            if !query.isEmpty {
                                Button("Clear Search") { query = "" }
                            } else {
                                Button("Restore Defaults") { reset = true }.disabled(copying)
                            }
                        }.frame(maxWidth: .infinity).padding(.vertical, 28)
                    }
                }.padding(.trailing, 10).padding(.vertical, 4)
            }
            .frame(minHeight: 115, idealHeight: 240, maxHeight: .infinity)
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(hover ? Color.accentColor : .clear, lineWidth: 2))
            .dropDestination(for: URL.self) { items, _ in
                guard !copying, items.allSatisfy(\.isFileURL) else { return false }
                add(items)
                return problem.isEmpty
            } isTargeted: { hover = $0 }
            Divider()
            footer
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !copying { reload() }
        }
        .onChange(of: check.running) {
            copying = check.running
            if !copying && check.passed == false {
                problem = check.text.split(separator: "\n").last.map(String.init) ?? "Location check failed."
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in check.shutdown() }
        .alert("Remove \(removing?.label ?? "location")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { item in
            Button("Cancel", role: .cancel) {}
            Button("Remove from List") { save(item, path: RunnerLocations.removed) }
        } message: { item in
            Text(item.removalHint + " Your files won’t be deleted. Restore brings back the default.")
        }
        .alert("Restore default locations?", isPresented: $reset) {
            Button("Cancel", role: .cancel) {}
            Button("Restore Defaults") { persist([:], message: "Restored default locations.") }
        } message: {
            Text("This resets custom paths and brings back removed rows. Additional cloned files are unchanged.")
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if copying {
                ProgressView().controlSize(.small)
                Text("Checking disposable locations…")
            } else if !problem.isEmpty {
                Text(problem).foregroundStyle(.red).textSelection(.enabled).lineLimit(3).help(problem)
            } else if didCheck && check.passed == true {
                Label(check.text.split(separator: "\n").last.map(String.init) ?? "Locations verified.", systemImage: "checkmark.circle.fill")
            } else if !message.isEmpty {
                Text(message).lineLimit(1).truncationMode(.middle)
                Button("Undo") { undo() }
            } else {
                Text("Drop files or folders to clone them for each test.").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Test Isolation") {
                problem = ""
                didCheck = true
                check.start(["locations", "--check"], cwd: .temporaryDirectory)
                copying = check.running
                if !copying { problem = check.text }
            }.buttonStyle(.borderedProminent).disabled(copying)
        }.font(.callout)
    }

    private func group<Rows: View>(_ title: String, detail: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 0, content: rows).padding(.horizontal, 12)
                .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 10))
        }
    }

    private func row(_ label: String, path: String, icon: String, custom: Bool,
                     edit: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(custom ? Color.indigo : .blue).frame(width: 18)
            Text(label).lineLimit(1).truncationMode(.middle).frame(width: 145, alignment: .leading).help(label)
            Text(path).font(.callout).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(custom ? .primary : .secondary).textSelection(.enabled).help(path)
            Spacer(minLength: 0)
            Button("Edit…", action: edit).controlSize(.small).accessibilityLabel("Edit " + label)
            Button(action: remove) { Image(systemName: "minus.circle").foregroundStyle(.secondary) }
                .buttonStyle(.plain).help("Remove from list").accessibilityLabel("Remove " + label)
        }.frame(height: 36).disabled(copying)
    }

    private func reload() {
        do {
            let next = try RunnerLocations.read(from: file)
            let selected = try store.read()
            if next != overrides || selected != paths { didCheck = false; message = "" }
            paths = selected
            overrides = next
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    private func choose(_ item: RunnerLocations.Entry) {
        let panel = NSOpenPanel()
        let app = item.id == "xcode"
        panel.title = item.label
        panel.prompt = "Choose"
        panel.canChooseFiles = app
        panel.canChooseDirectories = !app
        panel.canCreateDirectories = !app
        panel.message = item.kept ? "Select \(item.label)." : "Choose a parent folder. Tests use a new private subfolder inside it."
        if app {
            panel.allowedContentTypes = [.applicationBundle]
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
        } else if let value = overrides[item.id] {
            panel.directoryURL = URL(fileURLWithPath: value)
        }
        if panel.runModal() == .OK, let path = panel.url?.resolvingSymlinksInPath().path {
            save(item, path: path)
        }
    }

    private func save(_ item: RunnerLocations.Entry, path: String?) {
        var next = overrides
        next[item.id] = path
        persist(next, message: (path == RunnerLocations.removed ? "Removed " : path == nil ? "Restored " : "Updated ") + item.label)
    }

    private func persist(_ next: [String: String], message: String) {
        guard !copying else { return }
        do {
            try RunnerLocations.save(next, replacing: overrides, to: file)
            previous = overrides
            previousClones = nil
            overrides = next
            changed(message)
        } catch { problem = String(describing: error) }
    }

    private func chooseClone(replacing old: String? = nil) {
        let panel = NSOpenPanel()
        panel.directoryURL = old.map { store.home.appendingPathComponent($0).deletingLastPathComponent() } ?? store.home
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = old == nil
        panel.showsHiddenFiles = true
        panel.prompt = old == nil ? "Add" : "Replace"
        if panel.runModal() == .OK { add(panel.urls, replacing: old) }
    }

    private func add(_ urls: [URL], replacing old: String? = nil) {
        do {
            let next = try store.adding(urls, to: paths.filter { $0 != old })
            if old != nil && next.count != paths.count { throw Failure("That location is already listed.") }
            update(next, message: old == nil ? "Added locations." : "Updated location.")
        } catch { problem = String(describing: error) }
    }

    private func update(_ next: [String], message: String) {
        guard !copying else { return }
        do {
            try store.save(next, replacing: paths)
            previousClones = paths
            previous = nil
            paths = next
            changed(message)
        } catch { problem = String(describing: error) }
    }

    private func changed(_ text: String) {
        didCheck = false
        problem = ""
        message = text
    }

    private func undo() {
        if let previous { persist(previous, message: "") }
        else if let previousClones { update(previousClones, message: "") }
    }
}
