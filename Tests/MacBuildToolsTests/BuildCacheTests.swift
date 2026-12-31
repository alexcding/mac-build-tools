import Foundation
import Testing
@testable import MacBuildTools

@Test func cacheUsesXcodeDerivedDataName() {
    let path = "/Users/developer/Projects/Probe/DesktopProbe.xcodeproj"
    #expect(BuildCache().folder(URL(fileURLWithPath: path)).lastPathComponent == "DesktopProbe-asfpwzwaaclkgbbzbbzlhmytmnfp")
}

@Test func cacheClonesOnlyCleanMatchingWorktrees() throws {
    try Workspace.withTemporaryRoot { workspace in
        let fm = FileManager.default
        let base = workspace.root
        func write(_ text: String, _ path: URL) throws {
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: path, atomically: true, encoding: .utf8)
        }
        @discardableResult func runGit(_ dir: URL, _ args: String...) throws -> String {
            let p = Process(), output = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.currentDirectoryURL = dir
            p.arguments = ["-c", "user.name=Fixture", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args
            p.standardOutput = output
            try p.run()
            let result = output.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
            return String(decoding: result, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        let cache = BuildCache(derived: base.appendingPathComponent("Derived Data"), storage: CacheStorage(root: base.appendingPathComponent("Cache")), toolchain: Data("27C47".utf8))
        let project = base.appendingPathComponent("main/Demo.xcworkspace")
        let peer = base.appendingPathComponent("other/Demo.xcworkspace")
        let source = cache.folder(project).appendingPathComponent("SourcePackages")
        let dest = cache.folder(peer).appendingPathComponent("SourcePackages")
        let repo = source.appendingPathComponent("repositories/Lib")
        try write("original", repo.appendingPathComponent("file"))
        try runGit(repo, "init", "-q")
        try runGit(repo, "add", "file")
        try runGit(repo, "commit", "-qm", "initial")
        let rev = try runGit(repo, "rev-parse", "HEAD")
        try runGit(source, "clone", "-q", "--shared", repo.path, "checkouts/Lib")
        let artifact = source.appendingPathComponent("artifacts/Lib.xcframework/Info.plist")
        try write("fixture", artifact)
        let metadata = ["object": ["artifacts": [["path": artifact.path]]]]
        try JSONSerialization.data(withJSONObject: metadata).write(to: source.appendingPathComponent("workspace-state.json"))
        let pins = "{\"pins\":[{\"state\":{\"revision\":\"\(rev)\"}}]}"
        try write(pins, cache.lock(project))
        let root = project.deletingLastPathComponent()
        try runGit(root, "init", "-q")
        try runGit(root, "add", ".")
        try runGit(root, "commit", "-qm", "project")
        try runGit(root, "worktree", "add", "-q", "--detach", peer.deletingLastPathComponent().path)
        let second = base.appendingPathComponent("second/Demo.xcworkspace")
        try runGit(root, "worktree", "add", "-q", "--detach", second.deletingLastPathComponent().path)
        let nested = root.appendingPathComponent("App.xcodeproj")
        try write(pins, cache.lock(nested))
        try write(pins, cache.lock(root.appendingPathComponent("Pods/Vendor.xcodeproj")))
        #expect(cache.discover(in: base).map(\.path) == [nested.path, project.path])
        #expect(try cache.prepareSelected(peer, registered: []) == 0)
        try write("different", cache.lock(peer))
        #expect(try cache.prepareSelected(peer, registered: [project.path]) == 0)
        try write(pins, cache.lock(peer))
        let file = source.appendingPathComponent("checkouts/Lib/file")
        try write("edited", file)
        #expect(throws: Failure.self) { try cache.prepareSelected(peer, registered: [project.path]) }
        #expect(!fm.fileExists(atPath: dest.path))
        try write("original", file)
        let ignored = source.appendingPathComponent("checkouts/Lib/Sources/Generated.swift")
        try write("Sources/Generated.swift", source.appendingPathComponent("checkouts/Lib/.git/info/exclude"))
        try write("let local = true", ignored)
        #expect(throws: Failure.self) { try cache.prepareSelected(peer, registered: [project.path]) }
        #expect(try cache.storage.usage().snapshots == 0)
        try fm.removeItem(at: ignored)
        #expect(try cache.prepareSelected(peer, registered: [project.path]) == 1)
        #expect(!fm.fileExists(atPath: cache.folder(second).path))
        let copy = dest.appendingPathComponent("checkouts/Lib/file")
        try write("mine", copy)
        #expect(try cache.prepareSelected(peer, registered: [project.path]) == 0)
        #expect(try String(contentsOf: file, encoding: .utf8) == "original")
        #expect(try String(contentsOf: copy, encoding: .utf8) == "mine")
        try fm.removeItem(at: source)
        try runGit(copy.deletingLastPathComponent(), "fsck", "--no-dangling")
        #expect(try cache.storage.usage().snapshots == 1)
        try fm.removeItem(at: dest)
        let differentXcode = BuildCache(derived: cache.derived, storage: cache.storage, toolchain: Data("other".utf8))
        #expect(throws: Failure.self) { try differentXcode.prepareSelected(second, registered: [project.path]) }
        #expect(try cache.prepareSelected(second, registered: [project.path]) == 1)
        let restored = cache.folder(second).appendingPathComponent("SourcePackages")
        let state = try Data(contentsOf: restored.appendingPathComponent("workspace-state.json"))
        let object = try #require(JSONSerialization.jsonObject(with: state) as? [String: [String: [[String: String]]]])
        #expect(object["object"]?["artifacts"]?.first?["path"] == restored.appendingPathComponent("artifacts/Lib.xcframework/Info.plist").path)
        try cache.storage.clear()
        #expect(try cache.storage.usage().snapshots == 0)
        #expect(try String(contentsOf: restored.appendingPathComponent("checkouts/Lib/file"), encoding: .utf8) == "original")
        try runGit(restored.appendingPathComponent("checkouts/Lib"), "fsck", "--no-dangling")
    }
}

@Test func cacheEvictsOldestAndNeverClearsUnownedFiles() throws {
    try Workspace.withTemporaryRoot { workspace in
        let fm = FileManager.default
        let store = CacheStorage(root: workspace.root.appendingPathComponent("Cache"), limit: 10)
        let stage = workspace.root.appendingPathComponent("SourcePackages")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        try Data("123456".utf8).write(to: stage.appendingPathComponent("file"))
        try store.record(.init(hits: 5, misses: 3, mapped: true))
        let other = store.root.appendingPathComponent("unrelated")
        try Data("keep".utf8).write(to: other)
        let link = store.root.appendingPathComponent(String(repeating: "a", count: 64))
        try fm.createSymbolicLink(at: link, withDestinationURL: stage)
        let first = store.entry(project: stage, pins: Data("a".utf8), toolchain: Data())
        let second = store.entry(project: stage, pins: Data("b".utf8), toolchain: Data())
        try store.retain(stage, entry: first, origin: stage)
        try store.retain(stage, entry: second, origin: stage)
        #expect(store.snapshot(first) == nil)
        #expect(store.snapshot(second)?.bytes == 6)
        #expect(try store.usage().bytes == 6)
        try store.clear()
        #expect(try store.usage().report?.hits == 5)
        #expect(fm.fileExists(atPath: link.path) && fm.fileExists(atPath: other.path))
    }
}

@Test func cacheMappingIsOptInAndVersionGated() throws {
    try Workspace.withTemporaryRoot { workspace in
        let root = workspace.root
        let doc = root.appendingPathComponent("Probe.xcodeproj")
        let dd = root.appendingPathComponent("dd")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: false)
        func command(_ version: String) throws -> CacheCommand {
            let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version], format: .xml, options: 0)
            return CacheCommand(cache: BuildCache(toolchain: data), settings: [:])
        }
        let current = try command("27.3")
        #expect(current.compiler && !current.mapping)
        #expect(try command("26.2").mappings(doc, main: doc, derived: dd).isEmpty)
        let flags = current.mappings(doc, main: doc, derived: dd)
        #expect(flags.contains("CLANG_ENABLE_PREFIX_MAPPING=YES"))
        #expect(flags.contains { $0.contains("=/^dd-") && $0.contains("=/^wt-") })
        #expect(current.mappings(doc, main: doc, derived: root.appendingPathComponent("path with spaces")).isEmpty)
    }
}
