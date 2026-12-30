import SwiftUI
import UniformTypeIdentifiers

/// Only local preferences. No path in this file comes from a test submission.
struct RunnerLocations {
    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/TestRelay/Network/locations.json")
    struct Entry: Identifiable {
        let id: String
        let label: String
        let fallback: String

        init(_ id: String, _ label: String, _ fallback: String) {
            self.id = id
            self.label = label
            self.fallback = fallback
        }
    }
    static let groups: [(String, [Entry])] = [
        ("On the test host", [
            .init("xcode", "Xcode", "System selection"),
            .init("sessions", "Session files", "TestRelay › Network › Host › Sessions.noindex"),
            .init("home", "Temporary home", "Session › home"),
            .init("temp", "Temporary files", "Session › tmp")
        ]),
        ("Build and index", [
            .init("derived", "DerivedData", "Session › DerivedData"),
            .init("products", "Build products", "DerivedData › Build › Products"),
            .init("intermediates", "Intermediates", "DerivedData › Build › Intermediates.noindex"),
            .init("staging", "Install staging", "Session › Install")
        ]),
        ("Dependencies and caches", [
            .init("checkouts", "Package checkouts", "Session › SourcePackages"),
            .init("packages", "Package cache", "Session › PackageCache"),
            .init("modules", "Module cache", "DerivedData › ModuleCache.noindex"),
            .init("compilation", "Compilation cache", "DerivedData › CompilationCache.noindex"),
            .init("cache", "Developer tools cache", "Session › Caches")
        ]),
        ("Build scripts", [
            .init("archives", "Archives", "Session › Archives"),
            .init("exports", "Exports", "Session › Exports")
        ]),
        ("On the sending Mac", [
            .init("results", "Saved test results", "~/Library/Developer/TestRelay/Results")
        ])
    ]

    // Replace the unpredictable per-job name with <session> in the preview.
    static func localPath(_ item: Entry, _ overrides: [String: String]) -> String {
        let parent = overrides["sessions"] ?? "~/Library/Application Support/TestRelay/Network/Local/Sessions.noindex"
        let root = parent + "/<session>"
        if item.id == "sessions" { return root }
        let suffix = item.fallback.components(separatedBy: " › ").dropFirst().joined(separator: "/")
        if let custom = overrides[item.id] {
            return custom + "/<session>/" + (suffix as NSString).lastPathComponent
        }
        if item.fallback.hasPrefix("DerivedData › ") {
            let base = overrides["derived"].map { $0 + "/<session>" } ?? "Session"
            return base + "/DerivedData/" + suffix
        }
        return "Session/" + suffix
    }

    static func read(from file: URL = file) throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
    }

    static func save(_ selection: [String: String], replacing original: [String: String], to file: URL = file) throws {
        guard try read(from: file) == original else {
            throw Failure("Another process changed these locations. Reopen Locations to load the new settings.")
        }
        let files = FileManager.default
        for (_, group) in groups {
            for item in group {
                guard let path = selection[item.id] else { continue }
                var folder: ObjCBool = false
                guard path.hasPrefix("/"), !path.contains("\n"),
                      files.fileExists(atPath: path, isDirectory: &folder), folder.boolValue else {
                    throw Failure("Choose an available folder for \(item.label).")
                }
                if item.id == "xcode" {
                    guard path.hasSuffix(".app"), files.isExecutableFile(atPath: path + "/Contents/Developer/usr/bin/xcodebuild") else {
                        throw Failure("Choose an installed copy of Xcode.")
                    }
                } else if !files.isWritableFile(atPath: path) || !files.isExecutableFile(atPath: path) {
                    throw Failure("Choose a writable folder for \(item.label).")
                }
            }
        }
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(selection).write(to: file, options: .atomic)
    }
}

struct RunnerLocationsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var original: [String: String] = [:]
    @State private var selection: [String: String] = [:]
    @State private var problem = ""
    @State private var loaded = false
    var file = RunnerLocations.file

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Build locations").font(.title2.bold())
            Text("Each run uses a private subfolder in every build location. Returned test results are kept. Host changes apply the next time sharing starts.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(RunnerLocations.groups.indices, id: \.self) { index in
                        let group = RunnerLocations.groups[index]
                        VStack(alignment: .leading, spacing: 6) {
                            Text(group.0).font(.headline)
                            VStack(spacing: 0) {
                                ForEach(group.1) { item in
                                    if item.id != group.1.first?.id { Divider() }
                                    row(item)
                                }
                            }.padding(.horizontal, 12).background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10))
                            if group.0 == "Build scripts" {
                                Text("Scripts can use $TESTRELAY_ARCHIVES and $TESTRELAY_EXPORTS. The test command doesn’t create an archive or export automatically.")
                                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }.padding(.trailing, 10)
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red).font(.callout) }
            Divider()
            HStack {
                Button("Restore defaults") { selection.removeAll() }.disabled(selection.isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        try RunnerLocations.save(selection, replacing: original, to: file)
                        dismiss()
                    } catch { problem = String(describing: error) }
                }.keyboardShortcut(.defaultAction).disabled(!loaded || selection == original)
            }
        }
        .padding(22).frame(width: 632, height: 548)
        .onAppear {
            do {
                original = try RunnerLocations.read(from: file)
                selection = original
                loaded = true
            } catch { problem = "Couldn’t read saved locations. \(error.localizedDescription)" }
        }
    }

    private func row(_ item: RunnerLocations.Entry) -> some View {
        HStack(spacing: 8) {
            Text(item.label).frame(width: 150, alignment: .leading)
            Text(selection[item.id] ?? item.fallback)
                .font(.callout).foregroundStyle(selection[item.id] == nil ? .secondary : .primary)
                .lineLimit(1).truncationMode(.middle).help(selection[item.id] ?? item.fallback)
            Spacer(minLength: 0)
            if selection[item.id] != nil {
                Button { selection.removeValue(forKey: item.id) } label: {
                    Image(systemName: "arrow.counterclockwise")
                }.buttonStyle(.plain).help("Reset \(item.label)").accessibilityLabel("Reset \(item.label)")
            }
            Button("Choose…") { choose(item) }.controlSize(.small)
                .accessibilityLabel("Choose \(item.label)")
        }.frame(height: 34)
    }

    private func choose(_ item: RunnerLocations.Entry) {
        let panel = NSOpenPanel()
        let app = item.id == "xcode"
        panel.title = item.label
        panel.prompt = "Choose"
        panel.canChooseFiles = app
        panel.canChooseDirectories = !app
        panel.canCreateDirectories = !app
        panel.allowsMultipleSelection = false
        if app {
            panel.allowedContentTypes = [.applicationBundle]
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
        } else if let value = selection[item.id] {
            panel.directoryURL = URL(fileURLWithPath: value)
        }
        if panel.runModal() == .OK, let path = panel.url?.resolvingSymlinksInPath().path {
            selection[item.id] = path
            problem = ""
        }
    }
}
