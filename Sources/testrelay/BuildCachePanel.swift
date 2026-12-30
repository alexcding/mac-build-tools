import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class BuildCacheMonitor: ObservableObject {
    @Published var projects = UserDefaults.standard.stringArray(forKey: "cacheProjects") ?? [] {
        didSet { UserDefaults.standard.set(projects, forKey: "cacheProjects") }
    }
    @Published var automatic = UserDefaults.standard.bool(forKey: "cacheAutomatic") {
        didSet { UserDefaults.standard.set(automatic, forKey: "cacheAutomatic") }
    }
    @Published private(set) var checking = false
    @Published private(set) var messages: [String: String] = [:]
    @Published private(set) var prepared = 0

    @Published private(set) var usage = CacheStorage.Usage()
    @Published private(set) var notice = ""

    func refresh(clear: Bool = false) {
        guard !checking else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                usage = try await Task.detached(priority: .utility) {
                    let store = CacheStorage.standard
                    if clear { try store.clear() }
                    return try store.usage()
                }.value
                notice = clear ? "Package snapshots cleared." : ""
            } catch { notice = error.localizedDescription }
        }
    }

    func start() {
        Task { [weak self] in
            while self != nil {
                if self?.automatic == true { self?.scan() }
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
            }
        }
    }

    func scan() {
        guard !checking, !projects.isEmpty else { return }
        checking = true
        Task {
            defer { checking = false; refresh() }
            for path in projects {
                let result = await Task.detached(priority: .utility) { () -> (Int, String) in
                    do {
                        let count = try BuildCache().prepare(URL(fileURLWithPath: path))
                        return (count, count == 0 ? "No new matching worktrees" : "Prepared \(count) worktree\(count == 1 ? "" : "s")")
                    } catch let error as Failure { return (0, error.description) }
                    catch { return (0, error.localizedDescription) }
                }.value
                prepared += result.0
                messages[path] = result.1
            }
        }
    }

    func importFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Find projects and workspaces with a shared Package.resolved in this folder."
        panel.prompt = "Find Projects"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        checking = true
        Task {
            let matches = await Task.detached(priority: .utility) {
                BuildCache().discover(in: BuildCache.physical(url)).map(\.path)
            }.value.filter { !projects.contains($0) }
            checking = false
            let alert = NSAlert()
            if matches.isEmpty {
                alert.messageText = "No new projects found"
                alert.informativeText = "Choose a main Git checkout with resolved Swift packages. Linked worktrees and projects already listed are skipped."
                alert.runModal()
                return
            }
            alert.messageText = "Add \(matches.count) items to Build Cache?"
            alert.informativeText = "Only import trusted projects. This scans the folder once. New worktrees are matched through Git."
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 140))
            let list = NSTextView(frame: scroll.bounds)
            list.isEditable = false
            list.string = matches.joined(separator: "\n")
            scroll.documentView = list
            scroll.hasVerticalScroller = true
            alert.accessoryView = scroll
            alert.addButton(withTitle: "Add & Prepare")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                projects.append(contentsOf: matches)
                scan()
            }
        }
    }

    func add() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["xcodeproj", "xcworkspace"].compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose a trusted project or workspace from its main Git checkout. Mac Build Tools will prepare matching worktrees."
        panel.prompt = "Add & Prepare"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = BuildCache.physical(url).path
        if !projects.contains(path) { projects.append(path) }
        scan()
    }
}

struct BuildCachePanel: View {
    @ObservedObject var cache: BuildCacheMonitor
    @AppStorage("cacheCompiler") private var compiler = true
    @AppStorage("cacheMapping") private var mapping = false
    @State private var confirming = false
    @State private var setup = false
    @State private var copied = false

    private var hitDetail: String {
        guard let last = cache.usage.report else { return "No mbt builds yet" }
        return "\(last.misses) misses · " + (last.mapped ? "mapped paths" : "last build")
    }

    private var hits: String {
        guard let last = cache.usage.report else { return "—" }
        return "\(last.hits) / \(last.hits + last.misses)"
    }

    private func metric(_ name: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).foregroundStyle(.secondary)
            Text(value).font(.system(size: 23, weight: .semibold)).monospacedDigit()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func setting(_ name: String, detail: String, value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name).fontWeight(.medium)
                Text(detail).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch)
    }

    private var options: some View {
        VStack(spacing: 12) {
            setting("Prepare new worktrees automatically",
                    detail: "Check registered projects every 20 seconds while this app runs.", value: $cache.automatic)
                .onChange(of: cache.automatic) { _, on in if on { cache.scan() } }
            Divider()
            setting("Use Xcode compilation cache", detail: "Reuse matching compiler outputs with mbt xcodebuild.", value: $compiler)
            Divider()
            setting("Reuse compiled code across worktrees",
                    detail: "Experimental for Debug on Xcode 27.3+. Debugger paths may change.",
                    value: Binding(get: { compiler && mapping }, set: { mapping = $0 })).disabled(!compiler)
        }.padding(16).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 12))
    }

    private var projects: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Projects").font(.title3.bold())
                Spacer()
                Button("Import Folder…") { cache.importFolder() }
                Button { cache.add() } label: { Label("Add Project…", systemImage: "plus") }.buttonStyle(.borderedProminent)
            }.disabled(cache.checking)
            if cache.projects.isEmpty {
                HStack(spacing: 14) {
                    Image(systemName: "folder.badge.plus").font(.title).foregroundStyle(.tint)
                    Text("Add a trusted project or workspace from its main Git checkout. New worktrees get private APFS copies when package versions match.")
                        .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            }
            ForEach(cache.projects, id: \.self) { path in
                HStack {
                    Image(systemName: "hammer").foregroundStyle(.tint).font(.title2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(URL(fileURLWithPath: path).lastPathComponent).font(.headline)
                        Text(path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(path)
                        Text(cache.messages[path] ?? "Ready to check").font(.callout).textSelection(.enabled)
                    }
                    Spacer()
                    Button { cache.projects.removeAll { $0 == path } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).help("Stop tracking. Keep Xcode files.").disabled(cache.checking)
                }.padding(12).background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 10))
            }
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Xcode & CI").font(.title2.bold())
            Text("In Xcode").font(.headline)
            Text("For package reuse, add a project and prepare its worktrees before opening them. For compilation caching, add these lines to your build configuration (.xcconfig).")
            Text(CacheCommand.config).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            Button(copied ? "Copied" : "Copy Build Settings") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(CacheCommand.config, forType: .string)
            }
            Divider()
            Text("In Terminal or CI").font(.headline)
            Text("Replace xcodebuild with mbt xcodebuild for compiler statistics. Use --from followed by the main project path on a runner without registered projects.")
            Text("mbt xcodebuild -project App.xcodeproj -scheme App -configuration Debug build")
                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            Text("The CLI is inside Mac Build Tools.app/Contents/MacOS. The switches here don’t modify Xcode or project files.")
                .font(.callout).foregroundStyle(.secondary)
        }.padding(22).frame(width: 420).fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Build Cache").font(.title.bold())
                Spacer()
                Button("Xcode & CI…") { copied = false; setup = true }
                    .popover(isPresented: $setup) { instructions }
                Button { cache.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .labelStyle(.iconOnly).help("Refresh statistics").disabled(cache.checking)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 21) {
                    HStack(spacing: 16) {
                        metric("Worktrees prepared", value: String(cache.prepared), detail: "This session")
                        Divider()
                        metric("Compiler hits", value: hits, detail: hitDetail)
                        Divider()
                        metric("Snapshot storage", value: cache.usage.bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: cache.usage.bytes, countStyle: .binary),
                               detail: "\(cache.usage.snapshots) saved · 5 GiB limit")
                    }.padding(16).background(Color.accentColor.opacity(0.075), in: .rect(cornerRadius: 12))
                    projects
                    options
                }.padding(.vertical, 2)
            }
            Divider()
            HStack {
                Button("Clear Cache…") { confirming = true }.disabled(cache.checking || cache.usage.snapshots == 0)
                if cache.checking { ProgressView().controlSize(.small) }
                Text(cache.notice.isEmpty ? "Oldest snapshots are removed first." : cache.notice)
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Prepare Now") { cache.scan() }.disabled(cache.projects.isEmpty || cache.checking)
            }
        }
        .onAppear { cache.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in cache.refresh() }
        .alert("Clear package snapshots?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Cache", role: .destructive) { cache.refresh(clear: true) }
        } message: {
            Text("This removes only Mac Build Tools snapshots. Projects, worktrees and Xcode’s compiler cache stay intact.")
        }
    }
}
