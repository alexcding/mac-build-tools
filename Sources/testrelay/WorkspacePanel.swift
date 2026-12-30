import AppKit
import SwiftUI

enum DesktopLocation: String, CaseIterable, Identifiable {
    case project, home, desktop = "home/Desktop", documents = "home/Documents"
    case downloads = "home/Downloads", temp = "tmp", trash = "home/.Trash"
    var id: Self { self }
    var title: String { String(describing: self).capitalized }
    var icon: String {
        switch self {
        case .project: "folder"
        case .home: "house"
        case .desktop: "desktopcomputer"
        case .documents: "doc"
        case .downloads: "arrow.down.circle"
        case .temp: "clock"
        case .trash: "trash"
        }
    }
    static func title(at url: URL) -> String {
        switch url.lastPathComponent {
        case ".Trash": "Trash"
        case "tmp": "Temp"
        case "home": "Home"
        case "project": "Project"
        default: url.lastPathComponent
        }
    }
}

struct WorkspacePanel: View {
    enum Part { case combined, files, shell }
    let part: Part
    let showShell: () -> Void
    @ObservedObject var desktop: DesktopWorkspace
    @ObservedObject private var console: Console
    @State private var naming = false
    @State private var renaming: SessionFiles.Item?
    @State private var name = ""
    private var folder: URL { desktop.directory }
    private var selected: SessionFiles.Item? {
        get { desktop.selected }
        nonmutating set { desktop.selected = newValue }
    }
    @State private var items: [SessionFiles.Item] = []
    @State private var preview = ""
    @State private var error = ""
    @State private var hidden = false
    @State private var showLocation = false
    @State private var location = ""
    @State private var locationError = ""
    @FocusState private var editingLocation: Bool
    @FocusState private var editingScript: Bool
    @State private var revision = 0
    private var command: String { desktop.draft }
    @State private var watcher: DispatchSourceFileSystemObject?

    init(desktop: DesktopWorkspace, part: Part = .combined, showShell: @escaping () -> Void = {}) {
        self.desktop = desktop
        self.part = part
        self.showShell = showShell
        console = desktop.console
    }

    private var root: URL { desktop.workspace.root }
    private var relative: String { String(folder.path.dropFirst(root.path.count + 1)) }
    private var target: URL { selected?.url ?? folder }

    var body: some View {
        VStack(spacing: 0) {
            if part != .shell {
                HStack(spacing: 0) {
                    if part == .files {
                        favorites
                        Divider()
                    }
                    browser
                }
            }
            if part == .combined { Divider() }
            if part != .files { shell.padding(14) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if part != .shell { watchFolder() } }
        .onChange(of: folder) {
            if part != .shell {
                items = []
                preview = ""
                watchFolder()
                revision += 1
            }
        }
        .onChange(of: selected) { preview = ""; revision += 1 }
        .alert(renaming == nil ? "New Folder" : "Rename", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button(renaming == nil ? "Create" : "Rename") {
                do {
                    if let renaming {
                        try SessionFiles.move(renaming, to: folder, name: name, root: root)
                    } else {
                        try SessionFiles.newFolder(name, in: folder, root: root)
                    }
                    revision += 1
                } catch { self.error = String(describing: error) }
            }
        }
        .onDisappear { watcher?.cancel(); watcher = nil }
        .onChange(of: console.running) { if !console.running { revision += 1 } }
        .task(id: revision) {
            guard part != .shell else { return }
            do {
                let files = try await SessionFiles.contents(of: folder, root: root)
                guard !Task.isCancelled else { return }
                items = files
                if let selected { preview = try SessionFiles.preview(selected.url, root: root) }
                error = ""
            } catch {
                guard !Task.isCancelled else { return }
                self.error = String(describing: error)
                if selected == nil { items = [] }
                preview = ""
            }
        }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(part == .files ? DesktopLocation.title(at: folder) : "Files")
                        .font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { name = "untitled folder"; renaming = nil; naming = true } label: {
                        Image(systemName: "folder.badge.plus")
                    }.help("New Folder").accessibilityLabel("New Folder")
                    Button { hidden.toggle() } label: { Image(systemName: hidden ? "eye.slash" : "eye") }
                        .help(hidden ? "Hide hidden files" : "Show hidden files")
                    Button { revision += 1 } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
                    Button("Import…", action: importFile).disabled(console.running)
                }.controlSize(.small)
                if part == .combined {
                    Picker("Location", selection: Binding(
                        get: { String(relative.split(separator: "/").first ?? "") },
                        set: { navigate(root.appendingPathComponent($0, isDirectory: true)) }
                    )) {
                        Text("Project").tag("project")
                        Text("Home").tag("home")
                        Text("Temp").tag("tmp")
                    }.pickerStyle(.segmented).labelsHidden()
                }
                HStack(spacing: 8) {
                    Button {
                        if selected != nil { selected = nil; error = "" }
                        else { navigate(folder.deletingLastPathComponent()) }
                    } label: {
                        Image(systemName: selected == nil ? "arrow.up" : "chevron.left")
                    }.disabled(selected == nil && !relative.contains("/")).help("Back to folder")
                    Text(selected?.name ?? "/" + relative).font(.callout.monospaced())
                        .lineLimit(1).truncationMode(.middle).help(target.path)
                    Spacer(minLength: 0)
                    Button {
                        location = "/" + relative
                        locationError = ""
                        showLocation = true
                    } label: { Image(systemName: "folder.badge.gearshape") }
                        .help("Go to Folder… (⇧⌘G)").accessibilityLabel("Go to Folder")
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                        .popover(isPresented: $showLocation, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Go to Folder").font(.headline)
                                TextField("/project, ~ or /tmp", text: $location)
                                    .focused($editingLocation).onSubmit(goToFolder)
                                if !locationError.isEmpty {
                                    Text(locationError).font(.caption).foregroundStyle(.red)
                                }
                                HStack {
                                    Spacer()
                                    Button("Cancel") { showLocation = false }.keyboardShortcut(.cancelAction)
                                    Button("Go", action: goToFolder).keyboardShortcut(.defaultAction)
                                }
                            }.padding().frame(width: 320).onAppear { editingLocation = true }
                        }
                    Button { copyPath(target) } label: { Image(systemName: "doc.on.doc") }
                        .help("Copy full path")
                }.buttonStyle(.plain)
                if !error.isEmpty {
                    Text(error).foregroundStyle(.red).font(.caption).lineLimit(3).help(error)
                }
            }.padding(14)
            Divider()
            if let selected {
                VStack(alignment: .leading, spacing: 6) {
                    if let script = selected.command {
                        Button("Use in shell") { useScript(script) }
                            .controlSize(.small).help("Prepare the command for review before running it")
                    }
                    ScrollView([.horizontal, .vertical]) {
                        Text(preview).font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled).fixedSize()
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }.padding(12)
            } else {
                fileList
            }
        }
    }

    private var favorites: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Favorites").font(.caption.bold()).foregroundStyle(.secondary).padding(6)
            ForEach(DesktopLocation.allCases) { place in
                let url = root.appendingPathComponent(place.rawValue, isDirectory: true)
                Button { navigate(url) } label: {
                    Label(place.title, systemImage: place.icon)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).frame(height: 28)
                        .background(url.path == folder.path ? Color.accentColor.opacity(0.15) : .clear,
                                    in: .rect(cornerRadius: 7))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            Button { showShell() } label: { Label("Open Shell", systemImage: "terminal") }
                .buttonStyle(.plain).padding(6)
        }.padding(10).frame(width: 144).background(.thinMaterial)
    }

    private func useScript(_ script: String) {
        desktop.draft = script
        showShell()
    }

    private var fileList: some View {
        let visible = hidden ? items : items.filter { !$0.name.hasPrefix(".") }
        return ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(visible) { item in
                    Button {
                        if item.kind == .folder { navigate(item.url) }
                        else { selected = item }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: icon(item))
                                .foregroundStyle(item.kind == .folder ? Color.accentColor : .secondary)
                                .frame(width: 18)
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            if item.kind == .folder {
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            } else if item.kind == .file {
                                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.horizontal, 8).frame(height: 27).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(item.name)
                        .disabled(item.kind == .link || item.kind == .other)
                        .contextMenu {
                            Button("Copy path") { copyPath(item.url) }
                            if !DesktopLocation.allCases.contains(where: { root.appendingPathComponent($0.rawValue).path == item.url.path }) {
                                Button("Rename…") { name = item.name; renaming = item; naming = true }
                                let trash = root.appendingPathComponent("home/.Trash")
                                let inTrash = folder.path == trash.path
                                Button(inTrash ? "Move to Project" : "Move to Trash") {
                                    do {
                                        try SessionFiles.move(item, to: inTrash ? desktop.workspace.project : trash,
                                                              name: item.name, root: root)
                                        revision += 1
                                    } catch { self.error = String(describing: error) }
                                }
                            }
                            if let script = item.command { Button("Use in shell") { useScript(script) } }
                        }
                }
            }.padding(6)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if visible.isEmpty && error.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "folder").font(.title2)
                    Text("Empty folder").font(.callout)
                    Text("Import files or run a script in Shell.").font(.caption)
                }.foregroundStyle(.secondary)
            }
        }
    }

    private var shell: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Shell", systemImage: "terminal").font(.headline)
                Text("/" + relative).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if console.running {
                    Button("Stop") { console.cancel() }
                } else {
                    Button("Run") {
                        do {
                            let process = try desktop.shell(command, in: folder)
                            desktop.automation.reset()
                            console.start(process)
                            error = ""
                        }
                        catch { self.error = String(describing: error) }
                    }.buttonStyle(.borderedProminent)
                        .keyboardShortcut(editingScript ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if part == .shell && !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red) }
            ScriptEditor(text: $desktop.draft)
                .focused($editingScript)
                .frame(height: part == .shell ? 115 : 72).background(.background, in: .rect(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(.quaternary))
            HStack {
                Text(console.status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if command.isEmpty {
                    Button("Insert example") { desktop.draft = "printf 'hello from the test\\n' > sample.txt\ncat sample.txt" }
                        .buttonStyle(.link).font(.caption)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(console.text.isEmpty ? "Output appears here." : console.text)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(console.text.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    Color.clear.frame(height: 1).id("tail")
                }.onChange(of: console.text) { proxy.scrollTo("tail") }
            }.padding(8).frame(minHeight: 76, maxHeight: part == .shell ? .infinity : 76).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 7))
            Text("Use trusted scripts. Host files remain readable.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func icon(_ item: SessionFiles.Item) -> String {
        switch item.kind {
        case .folder: "folder.fill"
        case .file: item.command == nil ? "doc" : "terminal"
        case .link: "link"
        case .other: "questionmark.square"
        }
    }

    private func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    private func goToFolder() {
        do {
            navigate(try SessionFiles.location(location, in: folder, root: root))
            showLocation = false
        } catch { locationError = String(describing: error) }
    }

    private func navigate(_ url: URL) {
        selected = nil
        error = ""
        items = []
        desktop.browse(url)
        revision += 1
    }

    private func watchFolder() {
        watcher?.cancel()
        watcher = nil
        let fd = open(folder.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_DIRECTORY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { revision += 1 }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    private func importFile() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = true
        picker.prompt = "Copy into session"
        picker.message = "Copy one file or folder into /\(relative). Folder copies include hidden files."
        guard picker.runModal() == .OK, let url = picker.url else { return }
        do {
            let copy = try desktop.importProcess(url, in: folder)
            selected = nil
            error = ""
            console.start(copy)
        } catch { self.error = String(describing: error) }
    }
}

// Shell syntax must survive text entry unchanged. Disable typographic
// substitutions such as smart quotes and em dashes in this editor.
private struct ScriptEditor: NSViewRepresentable {
    @Binding var text: String
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { text.wrappedValue = editor.string }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator($text) }
    func makeNSView(context: Context) -> NSScrollView {
        let container = NSTextView.scrollableTextView()
        container.drawsBackground = false
        let editor = container.documentView as! NSTextView
        editor.isRichText = false
        editor.drawsBackground = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.textContainerInset = .init(width: 4, height: 8)
        editor.setAccessibilityLabel("Shell script")
        editor.delegate = context.coordinator
        return container
    }
    func updateNSView(_ container: NSScrollView, context: Context) {
        let editor = container.documentView as! NSTextView
        if editor.string != text { editor.string = text }
    }
}
