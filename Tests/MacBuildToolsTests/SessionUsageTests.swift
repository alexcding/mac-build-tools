import Darwin
import Foundation
import Testing
@testable import MacBuildTools

@Test func countOnlyPrivateWorkspaceData() async throws {
    let files = FileManager.default
    let workspace = try Workspace()
    defer { try? workspace.remove() }
    try files.createDirectory(at: workspace.project, withIntermediateDirectories: false)
    let root = try #require(SessionUsage.workspaceRoot(for: workspace.project))
    #expect(root.path == workspace.root.path)
    #expect(SessionUsage.workspaceRoot(for: files.homeDirectoryForCurrentUser) == nil)
    try Workspace.withTemporaryRoot { other in
        let file = other.root.appendingPathComponent("original")
        let clone = workspace.project.appendingPathComponent("copy")
        let data = Data(repeating: 0x44, count: 65_536)
        try data.write(to: file)
        try files.createSymbolicLink(at: workspace.root.appendingPathComponent("external"), withDestinationURL: other.root)
        try #require(clonefile(file.path, clone.path, 0) == 0)
        let shared = try #require(SessionUsage.storage(in: root))
        #expect(shared.logicalBytes == data.count)
        #expect(shared.privateBytes == 0)
        let added = workspace.project.appendingPathComponent(".hidden")
        try data.write(to: added)
        try files.linkItem(at: added, to: workspace.root.appendingPathComponent("hardlink"))
        let changed = try #require(SessionUsage.storage(in: root))
        #expect(changed.logicalBytes == data.count * 2)
        #expect(changed.privateBytes == data.count)
    }
    let result = await SessionUsage.measureStorage(for: workspace.project)
    #expect(result?.logicalBytes == 131072)
}

@Test func sessionProcessFootprint() {
    #expect((SessionUsage.footprint(getpid()) ?? 0) > 0)
    #expect(SessionUsage.footprint(-1) == nil)
}

@Test func decodeOlderActivityRecords() throws {
    let activity = Activity(kind: .command)
    let old = try JSONEncoder().encode(activity)
    let record = try JSONDecoder().decode(Activity.self, from: old)
    #expect(record.childPID == nil)
    #expect(record.hasViewer != true)
    let live = Activity(kind: .desktop, childPID: 9999, hasViewer: true)
    #expect(try JSONDecoder().decode(Activity.self, from: JSONEncoder().encode(live)) == live)
}
