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
    @Published private(set) var statuses: [String: BuildCache.Status] = [:]
    @Published private(set) var usage = CacheStorage.Usage()
    @Published private(set) var notice = ""

    init() {}

    /// Fixed content for layout tests. Nothing is read or saved.
    init(statuses: [String: BuildCache.Status], usage: CacheStorage.Usage) {
        _projects = Published(initialValue: statuses.keys.sorted())
        _statuses = Published(initialValue: statuses)
        _usage = Published(initialValue: usage)
        fixed = true
    }
    private var fixed = false

    func refresh(clear: Bool = false) {
        guard !checking, !fixed else { return }
        checking = true
        Task {
            await load(clear: clear)
            checking = false
        }
    }

    private func load(clear: Bool = false) async {
        let projects = projects
        do {
            let (next, read) = try await Task.detached(priority: .utility) {
                let store = CacheStorage.standard
                if clear { try store.clear() }
                let cache = BuildCache()
                let statuses = projects.compactMap { path in
                    (try? cache.status(URL(fileURLWithPath: path))).map { (path, $0) }
                }
                return (try store.usage(), Dictionary(statuses) { first, _ in first })
            }.value
            usage = next
            if statuses != read { statuses = read }
            notice = clear ? "Package snapshots cleared." : ""
        } catch { notice = error.localizedDescription }
    }

    func start() {
        Task { [weak self] in
            while self != nil {
                if self?.automatic == true { self?.scan() }
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
            }
        }
    }

    /// Every project, or one project with an optional single worktree.
    func scan(_ only: String? = nil, worktree: String? = nil) {
        guard !checking, !projects.isEmpty, !fixed else { return }
        checking = true
        Task {
            for path in projects where only == nil || only == path {
                messages[path] = await Task.detached(priority: .utility) { () -> String? in
                    do {
                        let count = try BuildCache().prepare(URL(fileURLWithPath: path), only: worktree.map { URL(fileURLWithPath: $0) })
                        return count == 0 ? nil : "Prepared \(count) worktree\(count == 1 ? "" : "s")"
                    } catch let error as Failure { return error.description }
                    catch { return error.localizedDescription }
                }.value
            }
            await load()
            checking = false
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
        scan(path)
    }
}

/// Every project with its worktrees. A project's name opens its branches.
struct BuildCachePanel: View {
    @ObservedObject var cache: BuildCacheMonitor
    var open: (String) -> Void = { _ in }
    @AppStorage("cacheCompiler") private var compiler = true
    @AppStorage("cacheMapping") private var mapping = false
    @State private var confirming = false
    @State private var setup = false
    @State private var choosing = false

    static func name(_ path: String) -> String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }

    private var detail: String {
        let all = cache.statuses.values.reduce(0) { $0 + $1.worktrees.count }
        let ready = cache.statuses.values.reduce(0) { $0 + $1.ready }
        if cache.projects.isEmpty { return "Reuse Swift packages across Git worktrees" }
        return all == 0 ? "No worktrees yet" : "\(ready) of \(all) worktrees are ready to build"
    }

    /// What is known, as bars.
    @ViewBuilder private var figures: some View {
        let all = cache.statuses.values.reduce(0) { $0 + $1.worktrees.count }, ready = cache.statuses.values.reduce(0) { $0 + $1.ready }
        let hits = cache.usage.report?.hits ?? 0, total = hits + (cache.usage.report?.misses ?? 0)
        VStack(spacing: 0) {
            BarRow(title: "Swift packages", value: short(cache.usage.bytes, of: 5), part: Double(cache.usage.bytes) / Double(5 << 30))
            // Rounded down, so 100% always means that nothing was compiled again.
            if total > 0 { BarRow(title: "Reused last build", value: "\(hits * 100 / total)%", part: min(Double(hits) / Double(total), 0.9)) }
            if all > 0 { BarRow(title: "Worktrees ready", value: "\(ready) of \(all)", part: min(Double(ready) / Double(all), 0.9)) }
        }
    }

    @ViewBuilder private var projects: some View {
        if cache.projects.isEmpty {
            Hero(title: "Share packages between worktrees",
                 detail: "Add a project you trust. New worktrees reuse the packages it already has.") {
                BranchArt()
            } actions: {
            }
        }
        ForEach(cache.projects, id: \.self) { path in
            ProjectSection(path: path, status: cache.statuses[path], message: cache.messages[path], busy: cache.checking,
                           open: { open(path) }, prepare: { cache.scan(path, worktree: $0) })
                .contextMenu {
                    Button("Prepare Now") { cache.scan(path) }.disabled(cache.checking)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    Divider()
                    Button("Remove from Build Cache") { cache.projects.removeAll { $0 == path } }.disabled(cache.checking)
                }
        }
    }

    @ViewBuilder private var options: some View {
        SectionTitle("Options")
        OptionToggle(title: "Prepare new worktrees", detail: "Checks every 20 seconds while the app is open.",
                     value: $cache.automatic)
            .onChange(of: cache.automatic) { _, on in if on { cache.scan() } }
        OptionToggle(title: "Use the Xcode compilation cache", detail: "For builds started with mbt xcodebuild.", value: $compiler)
        OptionToggle(title: "Reuse code across worktrees",
                     detail: "Experimental. Debug builds on Xcode 27.3 or later. Debugger paths may change.",
                     value: Binding(get: { compiler && mapping }, set: { mapping = $0 })).disabled(!compiler)
        Button("Xcode & CI") { choosing = false; setup = true }.padding(.top, 16)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageScroll {
                VStack(alignment: .leading, spacing: 16) {
                    CacheTotal(bytes: cache.usage.bytes, detail: detail) {
                        if cache.checking { ProgressView().controlSize(.small) }
                        Menu {
                            Button("Add Project…") { cache.add() }
                            Button("Import Folder…") { cache.importFolder() }
                        } label: { Label("Add", systemImage: "plus") }
                            .menuStyle(.button).disabled(cache.checking)
                        Button("Options") { choosing = true }
                            .popover(isPresented: $choosing) { VStack(alignment: .leading, spacing: 0) { options }.padding(18).frame(width: 320) }
                        Button("Clean Up…") { confirming = true }.disabled(cache.checking || cache.usage.snapshots == 0)
                    }
                    if !cache.notice.isEmpty { Text(cache.notice).foregroundStyle(.secondary) }
                    if !cache.projects.isEmpty { figures }
                    projects
                }
            }
        }
        .sheet(isPresented: $setup) {
            VStack(alignment: .trailing, spacing: 0) {
                XcodeSetup()
                Button("Done") { setup = false }.keyboardShortcut(.defaultAction).padding([.trailing, .bottom], 22)
            }
        }
        .onAppear { cache.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in cache.refresh() }
        .alert("Clear package snapshots?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Clean Up", role: .destructive) { cache.refresh(clear: true) }
        } message: {
            Text("This removes only Mac Build Tools snapshots. Projects, worktrees and Xcode’s compiler cache stay intact.")
        }
    }
}

private struct ProjectSection: View {
    let path: String
    let status: BuildCache.Status?
    let message: String?
    let busy: Bool
    let open: () -> Void
    let prepare: (String) -> Void
    private let shown = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                HStack(spacing: 11) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 26, height: 26).padding(.leading, 3)
                    Text(BuildCachePanel.name(path)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Spacer()
                    if let status, !status.worktrees.isEmpty { ReadyRing(ready: status.ready, total: status.worktrees.count) }
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }.frame(height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).help(path).accessibilityHint("Shows its worktrees as branches")
            if let message {
                Text(message).font(.callout).foregroundStyle(.secondary).padding(.leading, 37).textSelection(.enabled)
            }
            if let status {
                // New worktrees come first when the list is cut short.
                let all = status.worktrees.count <= shown ? status.worktrees
                    : status.worktrees.filter { $0.state == .waiting } + status.worktrees.filter { $0.state != .waiting }
                ForEach(Array(all.prefix(shown).enumerated()), id: \.element.id) { index, item in
                    row(item, packages: status.packages, last: index == min(all.count, shown) - 1)
                }
                if all.count > shown {
                    Button("Show All \(all.count) Worktrees", action: open).buttonStyle(.plain).foregroundStyle(.secondary)
                        .padding(.leading, 37).frame(height: 30)
                }
                if all.isEmpty {
                    Text("No worktrees yet").foregroundStyle(.secondary).padding(.leading, 37).frame(height: 30)
                }
            } else if !busy {
                Text("Couldn’t read this project. Check that it still exists.").foregroundStyle(.secondary)
                    .padding(.leading, 37).frame(height: 30)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(.primary.opacity(0.025), in: .rect(cornerRadius: 12))
    }

    private func row(_ item: BuildCache.Worktree, packages: Int, last: Bool) -> some View {
        HStack(spacing: 10) {
            Twig(last: last, color: item.color).frame(width: 44)
            Text(item.name).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle).help(item.project)
                .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if item.state == .waiting {
                    Button("Prepare") { prepare(item.project) }.controlSize(.small).disabled(busy)
                } else if case .differs = item.state {
                    Text("Versions differ")
                } else if let date = item.prepared {
                    Text(date, format: .relative(presentation: .named))
                }
            }.font(.callout).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }.frame(height: 36)
            .accessibilityElement(children: .contain).accessibilityHint(item.label(packages: packages))
    }
}

/// A worktree's branch, growing from the project's icon above.
private struct Twig: View {
    let last: Bool
    let color: Color
    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            var line = Path()
            line.move(to: CGPoint(x: 16, y: 0))
            line.addCurve(to: CGPoint(x: 34, y: mid), control1: CGPoint(x: 16, y: mid), control2: CGPoint(x: 22, y: mid))
            if !last {
                line.move(to: CGPoint(x: 16, y: 0))
                line.addLine(to: CGPoint(x: 16, y: size.height))
            }
            context.stroke(line, with: .color(Color(nsColor: .quaternaryLabelColor)), lineWidth: 1)
            context.fill(Path(ellipseIn: CGRect(x: 34, y: mid - 3, width: 6, height: 6)), with: .color(color.opacity(0.85)))
        }.accessibilityHidden(true)
    }
}

private extension BuildCache.Worktree {
    var color: Color {
        switch state {
        case .ready, .own: .ready
        case .differs: .orange
        case .waiting: .accentColor
        }
    }

    func label(packages: Int) -> String {
        switch state {
        case .ready: "\(packages) package\(packages == 1 ? "" : "s") ready"
        case .own: "Has its own versions"
        case .differs: "Package versions differ"
        case .waiting: "New worktree"
        }
    }
}

/// One project drawn like its repository: main at the top, each worktree a branch with its packages.
struct ProjectBranches: View {
    let path: String
    @ObservedObject var cache: BuildCacheMonitor
    let back: () -> Void
    @State private var explaining: String?

    private var status: BuildCache.Status { cache.statuses[path] ?? .init() }
    private var detail: String {
        let all = status.worktrees.count
        return all == 0 ? "No worktrees yet" : "\(status.ready) of \(all) worktrees have their packages"
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: BuildCachePanel.name(path), detail: detail, back: back) {
                if cache.checking { ProgressView().controlSize(.small) }
                Button("Open in Xcode") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                Button("Prepare Now") { cache.scan(path) }.disabled(cache.checking)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let message = cache.messages[path] {
                        Text(message).foregroundStyle(.secondary).textSelection(.enabled).padding(.bottom, 14)
                    }
                    trunk
                    LazyVStack(spacing: 0) { ForEach(status.worktrees) { row($0) } }
                }.padding(.horizontal, 28).padding(.vertical, 24)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { cache.refresh() }
    }

    private var trunk: some View {
        HStack(spacing: 0) {
            Circle().strokeBorder(.primary, lineWidth: 6).frame(width: 22, height: 22).padding(.leading, 11)
                .frame(width: 96, alignment: .leading)
            columns("Main checkout", "\(status.packages) package\(status.packages == 1 ? "" : "s"), shared from here") {
                Squares(count: status.packages, color: .primary)
            } trailing: { Text("Source").foregroundStyle(.secondary) }
        }.frame(height: 48)
    }

    private func columns(_ title: String, _ detail: String, @ViewBuilder squares: () -> some View,
                         @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            squares().frame(width: 176)
            trailing().frame(width: 84, alignment: .trailing)
        }
    }

    private func row(_ item: BuildCache.Worktree) -> some View {
        let shares = item.state == .ready
        return HStack(spacing: 0) {
            BranchLine(first: item.id == status.worktrees.first?.id, last: item.id == status.worktrees.last?.id,
                       joined: shares, color: shares ? .accentColor : Color(nsColor: .tertiaryLabelColor)).frame(width: 96)
            columns(item.name, line(item)) {
                Squares(count: status.packages, filled: shares)
            } trailing: {
                switch item.state {
                case .waiting:
                    Button("Prepare") { cache.scan(path, worktree: item.project) }.disabled(cache.checking)
                case .differs(let names):
                    Button("Why?") { explaining = item.id }
                        .popover(isPresented: Binding(get: { explaining == item.id }, set: { if !$0 { explaining = nil } })) {
                            why(names)
                        }
                default:
                    Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: item.project)) }.help("Open this worktree in Xcode")
                }
            }.help(item.project)
        }.frame(height: 80)
    }

    private func line(_ item: BuildCache.Worktree) -> String {
        switch item.state {
        case .ready:
            return "In place" + (item.prepared.map { " since " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "")
        case .own: return "Has its own package versions"
        case .differs(let names):
            return names.isEmpty ? "Its lock file differs" : "\(names.count) package\(names.count == 1 ? "" : "s") on other versions"
        case .waiting: return "New worktree"
        }
    }

    private func why(_ names: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Xcode will resolve these packages").font(.headline)
            Text("Packages are copied only when Package.resolved is the same in both checkouts, so a worktree never builds with the wrong version.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !names.isEmpty {
                Text(names.prefix(12).joined(separator: "\n") + (names.count > 12 ? "\nand \(names.count - 12) more" : ""))
                    .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            }
        }.padding(18).frame(width: 320, alignment: .leading)
    }
}

private struct BranchLine: View {
    let first: Bool
    let last: Bool
    let joined: Bool
    let color: Color

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            var curve = Path()
            curve.move(to: CGPoint(x: 22, y: 0))
            curve.addCurve(to: CGPoint(x: 74, y: mid), control1: CGPoint(x: 22, y: mid + 4), control2: CGPoint(x: 40, y: mid))
            context.stroke(curve, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: joined ? [] : [2, 6]))
            if !last {
                var trunk = Path()
                trunk.move(to: CGPoint(x: 22, y: 0))
                trunk.addLine(to: CGPoint(x: 22, y: size.height))
                context.stroke(trunk, with: .color(.primary), lineWidth: 3)
            }
            let end = CGRect(x: 69, y: mid - 7, width: 14, height: 14)
            context.fill(Path(ellipseIn: end), with: .color(joined ? color : .page))
            if !joined { context.stroke(Path(ellipseIn: end.insetBy(dx: 1.5, dy: 1.5)), with: .color(color), lineWidth: 3) }
        }
        .overlay(alignment: .topLeading) {
            // Meets the main checkout's ring, which stands in the row above.
            if first { Rectangle().fill(.primary).frame(width: 3, height: 14).offset(x: 20.5, y: -14) }
        }
        .accessibilityHidden(true)
    }
}

struct XcodeSetup: View {
    @State private var copied = false

    var body: some View {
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
}
