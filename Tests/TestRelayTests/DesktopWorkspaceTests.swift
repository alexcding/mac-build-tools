import Foundation
import Testing
@testable import testrelay

@MainActor
private func waitForExit(_ console: Console) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while console.running && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(!console.running)
}

@Test @MainActor func desktopCommandsShareTheAppWorkspace() async throws {
    let desktop = try DesktopWorkspace(display: 99, hasViewer: false)
    defer { desktop.finish() }
    let root = desktop.workspace.root
    let project = desktop.workspace.project
    let documents = root.appendingPathComponent("home/Documents")
    let app = Process()
    try desktop.prepare(app, in: project, args: ["/bin/true"])
    let command = try desktop.shell(#"""
        printf '%s' "$TESTRELAY_DISPLAY_ID" > report.txt
        cat report.txt > "$TESTRELAY_PROJECT/result"
        printf '%s' "$PWD"
        """#, in: documents)
    for key in ["PATH", "HOME", "TMPDIR", "TESTRELAY_PROJECT", "TESTRELAY_DISPLAY_ID"] {
        #expect(command.environment?[key] == app.environment?[key])
    }
    desktop.console.start(command)
    try await waitForExit(desktop.console)
    #expect(desktop.console.passed == true)
    #expect(desktop.console.text == documents.path)
    try await desktop.runStep(#"cmp result "$HOME/Documents/report.txt" && cp result "$TMPDIR/sample""#, timeout: 3000)
    let items = try SessionFiles.list(project, root: root)
    #expect(items.map(\.name) == ["result"])
    #expect(try SessionFiles.preview(root.appendingPathComponent("tmp/sample"), root: root) == "99")
    desktop.finish()
    #expect(!FileManager.default.fileExists(atPath: root.path))
    #expect(throws: Failure.self) { try desktop.shell("true", in: project) }
}

@Test @MainActor func importingAndRunningAQuotedScriptLeavesItsSourceIntact() async throws {
    let fixture = try Workspace()
    defer { try? fixture.remove() }
    let desktop = try DesktopWorkspace(display: 99, hasViewer: false)
    defer { desktop.finish() }
    let project = desktop.workspace.project
    let source = fixture.root.appendingPathComponent("it's a $(false) test.sh")
    let script = #"printf 'hello' > output.txt && printf 'edited' > "$0""#
    try script.write(to: source, atomically: true, encoding: .utf8)
    desktop.console.start(try desktop.importProcess(source, in: project))
    try await waitForExit(desktop.console)
    try #require(desktop.console.passed == true, "\(desktop.console.text)")
    #expect(throws: Failure.self) { try desktop.importProcess(source, in: project) }
    let items = try SessionFiles.list(project, root: desktop.workspace.root)
    let command = try #require(items.first?.command)
    try await desktop.runStep(command, timeout: 3000)
    #expect(try String(contentsOf: source, encoding: .utf8) == script)
    #expect(try SessionFiles.preview(project.appendingPathComponent("output.txt"), root: desktop.workspace.root) == "hello")
}

@Test @MainActor func browserRejectsLinksAndBoundsPreviews() throws {
    let fixture = try Workspace()
    defer { try? fixture.remove() }
    let desktop = try DesktopWorkspace(display: 99, hasViewer: false)
    defer { desktop.finish() }
    let root = desktop.workspace.root
    let folder = desktop.workspace.project
    let link = folder.appendingPathComponent("linked")
    let file = folder.appendingPathComponent("file")
    let fm = FileManager.default
    try fm.createSymbolicLink(at: link, withDestinationURL: fixture.root)
    try Data("outside".utf8).write(to: fixture.root.appendingPathComponent("test"))
    #expect(try SessionFiles.list(folder, root: root).first?.kind == .link)
    #expect(throws: Failure.self) { try SessionFiles.list(link, root: root) }
    #expect(throws: Failure.self) { try SessionFiles.preview(link.appendingPathComponent("test"), root: root) }
    #expect(throws: Failure.self) { try desktop.shell("true", in: fixture.root) }
    #expect(throws: Failure.self) { try desktop.importProcess(folder, in: folder) }
    try Data(repeating: 65, count: 100000).write(to: file)
    let preview = try SessionFiles.preview(file, root: root)
    #expect(preview.contains("Preview limited"))
    #expect(preview.utf8.count < 66000)
    try Data([0, 1]).write(to: file)
    #expect(try SessionFiles.preview(file, root: root).contains("Binary file"))
}

@Test @MainActor func scriptsReportErrorsAndStopOnCleanup() async throws {
    let fixture = try Workspace()
    defer { try? fixture.remove() }
    let desktop = try DesktopWorkspace(display: 99, hasViewer: false)
    defer { desktop.finish() }
    let forbidden = fixture.root.appendingPathComponent("host")
    let process = try desktop.shell("touch '\(forbidden.path)'", in: desktop.workspace.project)
    desktop.console.start(process)
    try await waitForExit(desktop.console)
    #expect(desktop.console.passed == false)
    #expect(!FileManager.default.fileExists(atPath: forbidden.path))
    await #expect(throws: Failure.self) { try await desktop.runStep("exit 37", timeout: 3000) }
    await #expect(throws: Failure.self) { try await desktop.runStep("sleep 20", timeout: 100) }
    let sleeper = try desktop.shell("sleep 20", in: desktop.workspace.project)
    desktop.console.start(sleeper)
    try #require(sleeper.isRunning)
    desktop.finish()
    try await waitForExit(desktop.console)
    #expect(!sleeper.isRunning)
    #expect(desktop.console.status == "Stopped")
}

@Test func runsRequireACommandAndBoundedTimeout() throws {
    let assertion = #"{"action":"expect","x":4,"y":5,"value":"ok"}"#
    for invalid in [#""value":" ""#, #""value":"true","milliseconds":0"#, #""value":"true","milliseconds":300001"#] {
        let input = #"[{"action":"run",\#(invalid)},\#(assertion)]"#
        #expect(throws: Failure.self) { try DesktopScript(app: nil, data: Data(input.utf8)) }
    }
    let valid = #"[{"action":"run","value":"echo ok","milliseconds":300000},\#(assertion)]"#
    #expect(try DesktopScript(app: nil, data: Data(valid.utf8)).steps.first?.action == .run)
}

@Test @MainActor func goToFolderStaysInSessionAndSupportsToolPaths() throws {
    let desktop = try DesktopWorkspace(display: 99, hasViewer: false)
    defer { desktop.finish() }
    let root = desktop.workspace.root
    let project = desktop.workspace.project
    let documents = root.appendingPathComponent("home/Documents")
    for path in ["/home/Documents", "~/Documents", documents.path] {
        #expect(try SessionFiles.location(path, in: project, root: root).path == documents.path)
    }
    #expect(try SessionFiles.location("Documents", in: root.appendingPathComponent("home"), root: root).path == documents.path)
    for path in ["/", "/Users", "../home", "/tmp/../../", "/project/missing"] {
        #expect(throws: Failure.self) { try SessionFiles.location(path, in: project, root: root) }
    }
}

@Test @MainActor func importingFoldersKeepsHiddenFilesAndLinks() async throws {
    let fixture = try Workspace()
    defer { try? fixture.remove() }
    let desktop = try DesktopWorkspace(display: 99, hasViewer: false)
    defer { desktop.finish() }
    let fm = FileManager.default
    let source = fixture.root.appendingPathComponent("Source folder")
    try fm.createDirectory(at: source, withIntermediateDirectories: false)
    try Data("fixture".utf8).write(to: source.appendingPathComponent(".hidden"))
    try fm.createSymbolicLink(atPath: source.appendingPathComponent("external").path,
                              withDestinationPath: fixture.root.path)
    let project = desktop.workspace.project
    desktop.console.start(try desktop.importProcess(source, in: project))
    try await waitForExit(desktop.console)
    try #require(desktop.console.passed == true, "\(desktop.console.text)")
    let imported = project.appendingPathComponent(source.lastPathComponent)
    let items = try SessionFiles.list(imported, root: desktop.workspace.root)
    #expect(items.first { $0.name == "external" }?.kind == .link)
    #expect(items.first { $0.name == ".hidden" }?.kind == .file)
    #expect(throws: Failure.self) { try desktop.importProcess(source, in: project) }
}

@Test @MainActor func backgroundJobsCannotHoldShellOutputOpen() async throws {
    let desktop = try DesktopWorkspace(display: 99, hasViewer: false)
    defer { desktop.finish() }
    let command = try desktop.shell("sleep 8 & echo ready", in: desktop.workspace.project)
    desktop.console.start(command)
    try await waitForExit(desktop.console)
    #expect(desktop.console.text == "ready\n")
    #expect(desktop.console.passed == true)
}
