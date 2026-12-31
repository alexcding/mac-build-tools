import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A project this Mac sends to a server, and what was chosen for it last.
struct RemoteProject: Codable, Identifiable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case run, test }
    /// The project or workspace in the main checkout.
    let path: String
    /// The same project in the chosen worktree. Nil is the main checkout.
    var worktree: String?
    var scheme: String?
    var server: String?
    /// Its scheme is in Xcode's own menu too.
    var inXcode = false
    var id: String { path }
    var name: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
}

/// What a project offers now, read from its files and Git's.
struct ProjectChoices: Equatable, Sendable {
    struct Place: Equatable, Identifiable, Sendable {
        let path: String
        let branch: String
        var id: String { path }
    }
    var places: [Place]
    var schemes: [String]

    static func read(_ path: String) -> Self? {
        let project = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let linked = ((try? BuildCache().peers(project)) ?? []).map { Place(path: $0.path, branch: BuildCache.branch(of: $0)) }
            .sorted { $0.branch.localizedStandardCompare($1.branch) == .orderedAscending }
        return Self(places: [Place(path: path, branch: BuildCache.branch(of: project))] + linked, schemes: schemes(project))
    }

    static func schemeFiles(_ project: URL) -> [URL] {
        let files = FileManager.default
        func list(_ folder: URL) -> [URL] { (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] }
        // A workspace's schemes can be kept in the projects beside it.
        let owners = [project] + (project.pathExtension == "xcworkspace"
            ? list(project.deletingLastPathComponent()).filter { $0.pathExtension == "xcodeproj" } : [])
        return owners.flatMap { list($0.appendingPathComponent("xcshareddata/xcschemes")) }.filter { $0.pathExtension == "xcscheme" }
    }

    private static func schemes(_ project: URL) -> [String] {
        let name = project.deletingPathExtension().lastPathComponent
        let found = Set(schemeFiles(project).map { $0.deletingPathExtension().lastPathComponent })
        // Xcode makes one named after the project when none is shared.
        return found.isEmpty ? [name] : found.sorted { a, b in
            (a == name) != (b == name) ? a == name : a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    /// The checkout a project is in, and the main one it belongs to.
    static func root(of project: URL) -> URL? {
        var root = project.deletingLastPathComponent()
        while root.path != "/" {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) { return root }
            root.deleteLastPathComponent()
        }
        return nil
    }

    static func main(of path: String) -> String? {
        let project = BuildCache.physical(URL(fileURLWithPath: path))
        guard let root = root(of: project) else { return nil }
        guard let link = try? String(contentsOf: root.appendingPathComponent(".git"), encoding: .utf8) else { return project.path }
        // "gitdir: MAIN/.git/worktrees/NAME"
        guard link.hasPrefix("gitdir: "), let end = link.range(of: "/.git/worktrees/") else { return nil }
        return String(link[link.index(link.startIndex, offsetBy: 8)..<end.lowerBound]) + project.path.dropFirst(root.path.count)
    }
}

/// A scheme of the person's own that Xcode's Run uses to open the app on a server. It builds nothing here.
enum RemoteScheme {
    static func name(_ scheme: String, _ server: String) -> String { "\(scheme) (\(server))" }

    static func folder(_ project: URL) -> URL { project.appendingPathComponent("xcuserdata/\(NSUserName()).xcuserdatad/xcschemes") }

    /// The app target is named for Analyze alone: Xcode then offers My Mac, and Run builds nothing.
    static func text(from source: Data, tool: String, root: String, arguments: [String]) throws -> Data {
        let document = try XMLDocument(data: source)
        guard let target = try document.nodes(forXPath: "/Scheme/LaunchAction/BuildableProductRunnable/BuildableReference").first else {
            throw Failure("This scheme doesn’t run an app.")
        }
        func element(_ name: String, _ attributes: [String: String] = [:], _ children: [XMLNode] = []) -> XMLElement {
            let element = XMLElement(name: name)
            for (key, value) in attributes.sorted(by: { $0.key < $1.key }) {
                let node = XMLNode(kind: .attribute)
                node.name = key
                node.stringValue = value
                element.addAttribute(node)
            }
            children.forEach { element.addChild($0.copy() as! XMLNode) }
            return element
        }
        let entry = element("BuildActionEntry", ["buildForAnalyzing": "YES", "buildForArchiving": "NO", "buildForProfiling": "NO",
                                                 "buildForRunning": "NO", "buildForTesting": "NO"], [target])
        let words = arguments.map { word in
            element("CommandLineArgument", ["argument": "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'", "isEnabled": "YES"])
        }
        let scheme = element("Scheme", ["LastUpgradeVersion": "2700", "version": "1.7"], [
            element("BuildAction", ["buildImplicitDependencies": "YES", "parallelizeBuildables": "YES"], [element("BuildActionEntries", [:], [entry])]),
            element("LaunchAction", ["allowLocationSimulation": "NO", "buildConfiguration": "Debug", "customWorkingDirectory": root,
                                     "debugDocumentVersioning": "NO", "ignoresPersistentStateOnLaunch": "NO", "launchStyle": "0",
                                     "selectedDebuggerIdentifier": "", "selectedLauncherIdentifier": "Xcode.IDEFoundation.Launcher.PosixSpawn",
                                     "useCustomWorkingDirectory": "YES"], [
                element("PathRunnable", ["FilePath": tool, "runnableDebuggingMode": "0"]),
                element("MacroExpansion", [:], [target]), element("CommandLineArguments", [:], words)
            ])
        ])
        let result = XMLDocument(rootElement: scheme)
        result.version = "1.0"
        result.characterEncoding = "UTF-8"
        return result.xmlData(options: .nodePrettyPrint)
    }

    /// Only a scheme written by install is ours to change or remove.
    static func ours(_ file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file), let document = try? XMLDocument(data: data),
              let program = try? document.nodes(forXPath: "/Scheme/LaunchAction/PathRunnable/@FilePath").first?.stringValue,
              let words = try? document.nodes(forXPath: "/Scheme/LaunchAction/CommandLineArguments/CommandLineArgument/@argument").compactMap(\.stringValue)
        else { return false }
        // A person's own scheme can start it too, with words of their own.
        return program.hasSuffix("/Contents/MacOS/mbt") && words.count == 8 && words.starts(with: ["'run'", "'--host'"]) && words.last == "'--show'"
    }

    static func install(_ project: URL, scheme: String, server: String, tool: String) throws {
        let files = FileManager.default
        guard let root = ProjectChoices.root(of: project) else { throw Failure("Choose a project in a Git repository.") }
        guard let source = ProjectChoices.schemeFiles(project).first(where: { $0.deletingPathExtension().lastPathComponent == scheme }) else {
            throw Failure("Share the \(scheme) scheme in Xcode first, under Manage Schemes.")
        }
        let file = folder(project).appendingPathComponent(name(scheme, server) + ".xcscheme")
        guard ignored(file, in: root) else {
            throw Failure("Git doesn’t ignore xcuserdata in this repository. Add it to .gitignore first, so the scheme stays yours.")
        }
        let relative = String(project.path.dropFirst(root.path.count + 1))
        let data = try text(from: Data(contentsOf: source), tool: tool, root: root.path,
                            arguments: ["run", "--host", server, "--project", relative, "--scheme", scheme, "--show"])
        if (try? Data(contentsOf: file)) == data { return }
        guard !files.fileExists(atPath: file.path) || ours(file) else { throw Failure("A scheme named \(name(scheme, server)) is there already.") }
        try files.createDirectory(at: folder(project), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    /// Removes the ones made here, but for the one named.
    static func remove(_ project: URL, except keep: String? = nil) {
        let list = (try? FileManager.default.contentsOfDirectory(at: folder(project), includingPropertiesForKeys: nil)) ?? []
        for file in list where file.pathExtension == "xcscheme" && file.deletingPathExtension().lastPathComponent != keep && ours(file) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func ignored(_ file: URL, in root: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["check-ignore", "-q", file.path]
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

@MainActor
final class RemoteProjects: ObservableObject {
    @Published private(set) var projects: [RemoteProject]
    @Published private(set) var choices: [String: ProjectChoices] = [:]
    @Published private(set) var problems: [String: String] = [:]
    /// Projects whose command is starting, with its process once there is one.
    @Published private(set) var starting: [String: pid_t] = [:]
    private let defaults: UserDefaults?
    private var reading = false
    private static let key = "remoteProjects"

    /// Without defaults nothing is read or saved, as in a test.
    init(defaults: UserDefaults? = .standard, projects: [RemoteProject] = [], choices: [String: ProjectChoices] = [:]) {
        self.defaults = defaults
        self.choices = choices
        self.projects = defaults?.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([RemoteProject].self, from: $0) } ?? projects
    }

    /// The command inside the app, under the name people type.
    private static var tool: String { toolURL.deletingLastPathComponent().appendingPathComponent("mbt").path }

    private func save() { if let data = try? JSONEncoder().encode(projects) { defaults?.set(data, forKey: Self.key) } }

    /// The first time, the projects already tested from here are listed.
    func seed(_ runs: [TestRun]) {
        guard let defaults, defaults.data(forKey: Self.key) == nil, !runs.isEmpty else { return }
        for run in runs where run.sender == nil && !run.path.hasPrefix("/private/") && !run.path.hasPrefix("/tmp/") && !run.path.hasPrefix("/var/") {
            guard let main = ProjectChoices.main(of: run.path), FileManager.default.fileExists(atPath: main),
                  !projects.contains(where: { $0.path == main }) else { continue }
            projects.append(RemoteProject(path: main, scheme: run.scheme, server: run.host))
        }
        save()
        refresh()
    }

    func add() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["xcodeproj", "xcworkspace"].compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose a project you trust. Its Git worktrees are listed with it."
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url, let main = ProjectChoices.main(of: url.path) else { return }
        if !projects.contains(where: { $0.path == main }) { projects.append(RemoteProject(path: main)); save() }
        refresh()
    }

    /// Takes it off the list. The project's own files stay.
    func remove(_ project: RemoteProject) {
        projects.removeAll { $0.id == project.id }
        problems[project.id] = nil
        save()
        if project.inXcode { sync(RemoteProject(path: project.path)) }
    }

    func update(_ project: RemoteProject) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }), projects[index] != project else { return }
        let before = projects[index]
        projects[index] = project
        save()
        if before.inXcode || project.inXcode { sync(project) }
    }

    func scheme(_ project: RemoteProject) -> String {
        let all = choices[project.path]?.schemes ?? []
        return project.scheme.flatMap { all.contains($0) || all.isEmpty ? $0 : nil } ?? all.first ?? project.name
    }

    func place(_ project: RemoteProject) -> String {
        project.worktree.flatMap { path in choices[project.path]?.places.contains { $0.path == path } == true ? path : nil } ?? project.path
    }

    func server(_ project: RemoteProject, _ macs: PairedMacs) -> String? {
        project.server.flatMap { name in macs.macs.contains { $0.id == name } ? name : nil } ?? macs.chosen ?? macs.macs.first?.id
    }

    /// What runs on a server beside the listed projects' own rows: from a terminal, another branch or Xcode.
    func others(_ running: [TestRun], on server: String, beside listed: [RemoteProject]) -> [TestRun] {
        let shown = Set(listed.compactMap { project in running.first { $0.host == server && $0.path == place(project) }?.id })
        return running.filter { $0.host == server && !shown.contains($0.id) }
    }

    func refresh() {
        guard defaults != nil, !reading, !projects.isEmpty else { return }
        reading = true
        let paths = projects.map(\.path)
        Task {
            let next = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: paths.compactMap { path in ProjectChoices.read(path).map { (path, $0) } })
            }.value
            let changed = projects.filter { $0.inXcode && choices[$0.path] != next[$0.path] }
            if next != choices { choices = next }
            reading = false
            changed.forEach(sync)
        }
    }

    /// Keeps the scheme in the main checkout and every worktree, a new one included.
    private func sync(_ project: RemoteProject) {
        guard defaults != nil else { return }
        let places = (ProjectChoices.read(project.path)?.places ?? []).map { URL(fileURLWithPath: $0.path) }
        let scheme = scheme(project), server = project.server, tool = Self.tool
        Task {
            let problem = await Task.detached(priority: .utility) { () -> String? in
                var problem: String?
                for place in places {
                    guard project.inXcode, let server else { RemoteScheme.remove(place); continue }
                    RemoteScheme.remove(place, except: RemoteScheme.name(scheme, server))
                    do { try RemoteScheme.install(place, scheme: scheme, server: server, tool: tool) }
                    // A branch without this scheme is left out. The main checkout says what is wrong.
                    catch where place.path == project.path { problem = (error as? Failure)?.description ?? error.localizedDescription }
                    catch {}
                }
                return problem
            }.value
            problems[project.id] = problem
        }
    }

    /// Its last command is still at work. An app it has open can be replaced.
    func waits(_ project: RemoteProject, _ running: [TestRun]) -> Bool {
        guard let pid = starting[project.id] else { return false }
        return !running.contains { $0.isApp && $0.pid == pid }
    }

    /// Sends the project as it is on disk now. An app this Mac already has open there is replaced.
    /// shows brings the app's window up here once it is on its way.
    func start(_ project: RemoteProject, action: RemoteProject.Action, server: String, runner: NetworkRunner, shows: Bool = false) {
        // Read now. The window's own list stands still while it is closed.
        let running = TestRun.load().filter(\.alive)
        guard !waits(project, running) else { return }
        var project = project
        project.server = server
        update(project)
        problems[project.id] = nil
        let place = URL(fileURLWithPath: place(project)), scheme = scheme(project)
        guard let root = ProjectChoices.root(of: place) else { problems[project.id] = "This project is no longer in a Git repository."; return }
        running.filter { $0.isApp && $0.host == server }.forEach { $0.stop(runner) }
        let relative = String(place.path.dropFirst(root.path.count + 1))
        let process = Process(), errors = Pipe()
        process.executableURL = toolURL
        process.arguments = [action.rawValue, "--host", server, "--project", relative, "--scheme", scheme] + (shows && action == .run ? ["--show"] : [])
        process.currentDirectoryURL = root
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        do { try process.run() } catch { problems[project.id] = error.localizedDescription; return }
        starting[project.id] = process.processIdentifier
        let id = project.id, pid = process.processIdentifier
        Task {
            let text = await Task.detached {
                // Read to the end, so the command never waits on a full pipe.
                var tail = Data()
                while case let data = errors.fileHandleForReading.availableData, !data.isEmpty { tail = Data((tail + data).suffix(2000)) }
                process.waitUntilExit()
                return String(decoding: tail, as: UTF8.self)
            }.value
            guard starting[id] == pid else { return }
            starting[id] = nil
            // A stop is the person's. A failed test has its own page.
            if let line = text.split(separator: "\n").last(where: { $0.hasPrefix("Mac Build Tools runner failed. ") }) {
                problems[id] = String(line.dropFirst(31))
            }
        }
    }
}

/// An app open on another Mac, as large as the page allows. Only its own windows are in the picture.
struct AppPage: View {
    let run: TestRun
    @ObservedObject var store: RunStore
    let runner: NetworkRunner
    let back: () -> Void
    @State private var stopping = false
    @State private var picture: NSImage?
    @State private var pipe: AppInputPipe?

    private var alive: Bool { store.live.contains(run.id) }
    private var steps: [String] { ["Copying", "Building", "Open"] }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: run.scheme, detail: run.origin, back: back) {
                if alive { Button(stopping ? "Stopping…" : "Stop") { stopping = true; run.stop(runner) }.disabled(stopping) }
            }
            Divider()
            if alive, let picture {
                Image(nsImage: picture).resizable().interpolation(.high).scaledToFit().accessibilityLabel("\(run.scheme), open on \(run.place)")
                    .overlay { if let pipe { AppInputView { pipe.send($0) } } }
                    .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
                // Only the Mac that sent it has a way in.
                if pipe == nil, run.sender == nil {
                    Text("You can only watch. To click and type here, choose Allow Accessibility in Mac Build Tools on \(run.place), then run it again.")
                        .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.bottom, 16)
                }
            } else {
                VStack(spacing: 12) {
                    if alive { ProgressView() }
                    Text(alive && run.phase == "Open" ? "Waiting for the app’s window…" : run.summary(alive: alive)).font(.title2.bold())
                    if alive, let now = run.activity { Text(now).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    if alive { Text(run.started, style: .timer).monospacedDigit().foregroundStyle(.secondary) }
                    if let problem = run.problem, !problem.isEmpty {
                        Text(problem).foregroundStyle(.red).textSelection(.enabled).multilineTextAlignment(.center)
                    }
                }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { if alive { store.watching = run.id } }
        // The next page appears before this one goes.
        .onDisappear { if store.watching == run.id { store.watching = nil } }
        .task(id: alive) {
            let file = store.directory.appendingPathComponent(run.id + ".jpg")
            let input = store.directory.appendingPathComponent(run.id + ".input")
            var shown: Date?
            // The file is replaced whole, up to ten times a second.
            while alive, !Task.isCancelled {
                let next = await Task.detached { [shown] () -> (Date, Data)? in
                    guard let date = try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, date != shown,
                          let data = try? Data(contentsOf: file) else { return nil }
                    return (date, data)
                }.value
                if let next, let image = NSImage(data: next.1) { shown = next.0; picture = image }
                if AppInputPipe.ready(input) != (pipe != nil) { pipe = pipe == nil ? AppInputPipe(input) : nil }
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }
}
