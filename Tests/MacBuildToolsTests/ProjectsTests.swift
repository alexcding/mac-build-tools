import Foundation
import Testing
@testable import MacBuildTools

private func git(_ folder: URL, _ arguments: String...) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "core.hooksPath=/dev/null"] + arguments
    process.currentDirectoryURL = folder
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, "git \(arguments)")
}

private let app = """
<Scheme version="1.7"><LaunchAction buildConfiguration="Debug"><BuildableProductRunnable>
<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="ABC" BuildableName="My App.app" BlueprintName="My App" ReferencedContainer="container:My App.xcodeproj"/>
</BuildableProductRunnable></LaunchAction></Scheme>
"""

@Test func aProjectHasItsWorktreesAndASchemeInXcode() throws {
    try Workspace.withTemporaryRoot { tmp in
        let files = FileManager.default, main = BuildCache.physical(tmp.root).appendingPathComponent("main"), tree = BuildCache.physical(tmp.root).appendingPathComponent("tree")
        let project = main.appendingPathComponent("mac/My App.xcodeproj"), schemes = project.appendingPathComponent("xcshareddata/xcschemes")
        try files.createDirectory(at: schemes, withIntermediateDirectories: true)
        try Data(app.utf8).write(to: schemes.appendingPathComponent("My App.xcscheme"))
        try Data("<Scheme/>".utf8).write(to: schemes.appendingPathComponent("Checks.xcscheme"))
        try git(main, "init", "-q", "-b", "trunk")
        try git(main, "add", ".")
        try git(main, "commit", "-qm", "one")
        try git(main, "worktree", "add", "-q", "-b", "fix/one", tree.path)
        let linked = tree.appendingPathComponent("mac/My App.xcodeproj")
        let choices = try #require(ProjectChoices.read(project.path))
        #expect(choices.places == [.init(path: project.path, branch: "trunk"), .init(path: linked.path, branch: "fix/one")])
        #expect(choices.schemes == ["My App", "Checks"])
        #expect(ProjectChoices.main(of: linked.path) == project.path && ProjectChoices.main(of: project.path) == project.path)

        // Nothing is written where Git would show it.
        let tool = "/Applications/Mac Build Tools.app/Contents/MacOS/mbt"
        #expect(throws: Failure.self) { try RemoteScheme.install(linked, scheme: "My App", server: "mini", tool: tool) }
        #expect(!files.fileExists(atPath: RemoteScheme.folder(linked).path))
        try Data("xcuserdata/\n".utf8).write(to: tree.appendingPathComponent(".gitignore"))
        #expect(throws: Failure.self) { try RemoteScheme.install(linked, scheme: "Checks", server: "mini", tool: tool) }
        try RemoteScheme.install(linked, scheme: "My App", server: "mini", tool: tool)
        let file = RemoteScheme.folder(linked).appendingPathComponent("My App (mini).xcscheme")
        let made = try XMLDocument(data: Data(contentsOf: file))
        func value(_ path: String) throws -> [String] { try made.nodes(forXPath: path).compactMap(\.stringValue) }
        #expect(try value("//BuildActionEntry/@buildForRunning") == ["NO"] && value("//BuildActionEntry/@buildForAnalyzing") == ["YES"])
        #expect(try value("//BuildActionEntry/BuildableReference/@BlueprintIdentifier") == ["ABC"])
        #expect(try value("//PathRunnable/@FilePath") == [tool] && value("//LaunchAction/@customWorkingDirectory") == [tree.path])
        #expect(try value("//CommandLineArgument/@argument") == ["'run'", "'--host'", "'mini'", "'--project'", "'mac/My App.xcodeproj'", "'--scheme'", "'My App'", "'--show'"])

        // A person's own scheme beside it is never taken away or replaced.
        let own = RemoteScheme.folder(linked).appendingPathComponent("My App (air).xcscheme")
        try Data(app.utf8).write(to: own)
        #expect(throws: Failure.self) { try RemoteScheme.install(linked, scheme: "My App", server: "air", tool: tool) }
        let tests = RemoteScheme.folder(linked).appendingPathComponent("My tests.xcscheme")
        try RemoteScheme.text(from: Data(app.utf8), tool: tool, root: tree.path, arguments: ["test", "--host", "mini"]).write(to: tests)
        RemoteScheme.remove(linked)
        #expect(!files.fileExists(atPath: file.path) && files.fileExists(atPath: own.path) && files.fileExists(atPath: tests.path))
    }
}

@Test func anAppRunSaysWhatHappened() throws {
    func run(_ fields: String) throws -> TestRun {
        try JSONDecoder().decode(TestRun.self, from: Data(#"{"id":"A","kind":"app","pid":1,"project":"P","scheme":"S","path":"/p","branch":"b","phase":"Finished","started":0,"ended":1,"tests":[],\#(fields)}"#.utf8))
    }
    #expect(try run(#""code":65"#).summary(alive: false) == "Couldn’t open")
    #expect(try run(#""code":1,"opened":true"#).summary(alive: false) == "Quit with an error")
    #expect(try run(#""code":0,"opened":true"#).summary(alive: false) == "Closed")
    #expect(try run(#""code":130,"stopped":true"#).summary(alive: false) == "Closed")
}
