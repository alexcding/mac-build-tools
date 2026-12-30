import SwiftUI
import Testing
@testable import testrelay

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

@Test @MainActor func menuLayouts() throws {
    let _ = NSApplication.shared
    let worker = Activity(kind: .desktop, childPID: getpid(), hasViewer: true, project: "DesktopProbe")
    let local = Activity(kind: .command, childPID: getpid(), project: "TestRelay")
    let other = Activity(kind: .ios, worker: "mctest2", project: "Mobile")
    let demo = NSHostingView(rootView: Dashboard())
    demo.frame = CGRect(x: 0, y: 0, width: 850, height: 620)
    demo.layoutSubtreeIfNeeded()
    let rep = try #require(demo.bitmapImageRepForCachingDisplay(in: demo.bounds))
    demo.cacheDisplay(in: demo.bounds, to: rep)
    let frame = try #require(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.75]))
    let cards: [UUID: CardContent] = [
        worker.id: .image(frame), local.id: .files(["Package.swift", "README.md", "Scripts", "Sources"]),
        other.id: .unavailable("Enable desktop previews in the worker account.")
    ]
    for name in ["empty", "compact", "single"] {
        let menu = ActivityMenu(jobs: name == "empty" ? [] : name == "single" ? [worker] : [worker, local, other],
                                content: cards, select: { _ in }, open: {})
        let view = NSHostingView(rootView: menu.background(Color(nsColor: .windowBackgroundColor)))
        let size = view.fittingSize
        #expect(size.width == 404)
        #expect(size.height > 170 && size.height < 500)
        view.frame = CGRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        if let dir = ProcessInfo.processInfo.environment["TESTRELAY_MENU_PREVIEW"] {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/" + name + ".png"))
        }
    }
}
