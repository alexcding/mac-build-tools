import Foundation
import Testing
@testable import MacBuildTools

@Test func activityRecords() throws {
    try Workspace.withTemporaryRoot { tmp in
        let location = tmp.root.appendingPathComponent("cards")
        let folder = tmp.root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["B", "A", ".secret"] { try Data().write(to: folder.appendingPathComponent(name)) }
        let job = Activity(kind: .command, workspace: folder)
        let ui = Activity(kind: .mac, worker: NSUserName())
        let first = try #require(job.publish(in: location))
        let second = try #require(ui.publish(in: location))
        #expect(Set(Activity.current(in: location).map(\.id)) == Set([job.id, ui.id]))
        #expect(CardContent.load(job) == .files(["A", "B"]))
        #expect(CardContent.load(ui) == .unavailable("Desktop previews require another login."))
        #expect(PreviewServer.start(id: ui.id, viewer: getuid(), enabled: true) == nil)
        try FileManager.default.removeItem(at: first)
        #expect(Activity.current(in: location).map(\.id) == [ui.id])
        try FileManager.default.removeItem(at: second)
        #expect(Activity.current(in: location).isEmpty)
    }
}

@Test func previewProtocol() throws {
    let id = UUID()
    let path = Activity.previewPath(id)
    let server = try Channel()
    try server.listenForJobs(at: path)
    defer { unlink(path) }
    let client = try Channel()
    client.limitWait(seconds: 1)
    try client.connectTo(getuid(), path: path)
    let peer = try Channel(accept(server.fd, nil, nil))
    try peer.authenticate(getuid())
    let testData = Data([1, 2, 3, 4])
    try peer.send(.preview, testData)
    let (kind, reply) = try client.receive()
    #expect(kind == .preview)
    #expect(reply == testData)
}
