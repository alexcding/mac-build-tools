import AppKit
import MacBuildToolsKit
import Testing
@testable import MacBuildTools

@Test func developerProfileIsDisposable() throws {
    let files = FileManager.default
    try Workspace.withTemporaryRoot { fixture in
        let user = fixture.root
        let entries = [".local/bin/hello", "Applications/Example.app/Contents/data",
                       ".config/example/config", ".rustup/settings.toml", ".ssh/private"]
        for name in entries {
            let url = user.appendingPathComponent(name)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("source".utf8).write(to: url)
        }
        let bin = user.appendingPathComponent(".local/bin")
        let executable = bin.appendingPathComponent("hello")
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try files.createSymbolicLink(at: bin.appendingPathComponent("alias"), withDestinationURL: executable)
        let home = try Workspace.withTemporaryRoot { job in
            let dest = job.root.appendingPathComponent("home")
            try files.createDirectory(at: dest, withIntermediateDirectories: false)
            var env = ["PATH": bin.path + ":/usr/bin", "CARGO_HOME": user.appendingPathComponent(".cargo").path]
            try DeveloperEnvironment(source: user).prepare(home: dest, extra: [".config/example"], environment: &env)
            #expect(env["PATH"]?.hasPrefix(dest.path + "/.local/bin:") == true)
            #expect(env["CARGO_HOME"] == dest.path + "/.cargo")
            #expect(env["MBT_APPLICATIONS"]?.contains(":/Applications:") == true)
            #expect(!files.fileExists(atPath: dest.path + "/.ssh/private"))
            #expect(dest.appendingPathComponent(".local/bin/alias").resolvingSymlinksInPath().path == dest.resolvingSymlinksInPath().path + "/.local/bin/hello")
            for name in entries.dropLast() {
                let copy = dest.appendingPathComponent(name)
                #expect(try Data(contentsOf: copy) == Data("source".utf8))
                try Data("modified".utf8).write(to: copy)
            }
            return dest
        }
        #expect(!files.fileExists(atPath: home.path))
        for name in entries {
            #expect(try Data(contentsOf: user.appendingPathComponent(name)) == Data("source".utf8))
        }
    }
}

@Test func rejectsProfileEscape() throws {
    try Workspace.withTemporaryRoot { fixture in
        let user = fixture.root
        let files = FileManager.default
        try files.createSymbolicLink(atPath: user.path + "/outside", withDestinationPath: "/")
        for path in ["/etc", "..", "outside", "bin", ".local/../../etc"] {
            try Workspace.withTemporaryRoot { job in
                var env: [String: String] = [:]
                #expect(throws: Failure.self) {
                    try DeveloperEnvironment(source: user).prepare(home: job.root, extra: [path], environment: &env)
                }
            }
        }
    }
}

@Test @MainActor func independentViews() throws {
    _ = NSApplication.shared
    let first = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 140))
    let second = NSView(frame: first.frame)
    let a = NSTextField(string: "")
    let b = NSTextField(string: "")
    a.frame = NSRect(x: 10, y: 10, width: 200, height: 30)
    b.frame = a.frame
    first.addSubview(a)
    second.addSubview(b)
    let left = try OffscreenView(first)
    let right = try OffscreenView(second)
    #expect(throws: OffscreenView.InputError.self) { try right.type("unfocused") }
    let initial = try left.snapshot()
    try left.click(x: 100, y: 115)
    #expect(try left.snapshot() != initial)
    try right.click(x: 50, y: 115)
    try right.type("second")
    try left.type("first")
    #expect(left.pointer != right.pointer)
    #expect(a.stringValue == "first" && b.stringValue == "second")
    #expect(first.window == nil && second.window == nil)
    #expect(throws: OffscreenView.InputError.self) { try left.click(x: -1, y: 0) }
    #expect(throws: OffscreenView.InputError.self) { try left.type("unfocused") }
    #expect(throws: OffscreenView.InputError.self) { try OffscreenView(a) }
}

@Test func localMenuOnlyReadsPublishedFrames() throws {
    try Workspace.withTemporaryRoot { session in
        let record = Activity(kind: .offscreen, workspace: session.project)
        let path = session.root.appendingPathComponent("frame.png")
        let external = session.root.appendingPathComponent("other")
        let bytes = Data([137,80,78,71,13,10,26,10])
        try bytes.write(to: external)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: external)
        #expect(CardContent.load(record) != .image(bytes))
        try FileManager.default.removeItem(at: path)
        try bytes.write(to: path)
        #expect(CardContent.load(record) == .image(bytes))
    }
}
