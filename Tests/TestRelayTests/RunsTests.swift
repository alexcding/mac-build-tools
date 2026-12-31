import SwiftUI
import Testing
@testable import testrelay

private func record(_ id: String, _ fields: [String: Any], in folder: URL) throws {
    var item: [String: Any] = ["id": id, "pid": 1, "project": "Orbit", "scheme": "Orbit", "path": "/src/Orbit.xcodeproj", "branch": "main",
                               "engine": "mac", "phase": "Finished", "started": Date().timeIntervalSince1970 - 400, "tests": [[String: Any]]()]
    item.merge(fields) { $1 }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: item).write(to: folder.appendingPathComponent(id + ".json"))
}

private func tests(_ states: String) -> [[String: Any]] {
    states.enumerated().map { index, state in
        var item: [String: Any] = ["name": "NotesTests/testStep\(index)", "state": ["p": "passed", "f": "failed", "r": "running"][state]!]
        if state != "r" { item["seconds"] = 1.25 + Double(index) }
        if state == "f" { item["message"] = "XCTAssertEqual failed: (\"\") is not equal to (\"Trip plan\")" }
        return item
    }
}

/// Seconds since 1970 when this process started, so a record can pass for one of its own runs.
private var processStart: Double {
    var info = proc_bsdinfo()
    _ = proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
    return Double(info.pbi_start_tvsec)
}

@Test func runRecordsTellWhatHappened() throws {
    try Workspace.withTemporaryRoot { tmp in
        let folder = tmp.root.appendingPathComponent("Runs")
        let now = Date().timeIntervalSince1970
        try record("PASS", ["started": now - 10, "ended": now, "code": 0, "tests": tests("ppp")], in: folder)
        try record("FAIL", ["started": now - 20, "ended": now, "code": 65, "tests": tests("pfp")], in: folder)
        try record("BROKEN", ["started": now - 30, "ended": now, "code": 1, "problem": "No template"], in: folder)
        try record("STOP", ["started": now - 40, "ended": now, "code": 130, "stopped": true], in: folder)
        try record("LOST", ["started": now - 50, "phase": "Testing", "tests": tests("pr")], in: folder)
        try record("LIVE", ["started": processStart, "pid": getpid(), "phase": "Testing", "host": "mini", "tests": tests("ppr")], in: folder)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("BAD.json"))
        let runs = Dictionary(uniqueKeysWithValues: TestRun.load(from: folder).map { ($0.id, $0) })
        #expect(runs.count == 6)
        #expect(runs["PASS"]?.summary(alive: false) == "3 passed")
        #expect(runs["FAIL"]?.summary(alive: false) == "1 of 3 failed")
        #expect(runs["BROKEN"]?.summary(alive: false) == "Couldn’t finish")
        #expect(runs["BROKEN"]?.outcome(alive: false) == .failed)
        #expect(runs["STOP"]?.summary(alive: false) == "Stopped")
        #expect(runs["LOST"]?.alive == false && runs["LOST"]?.summary(alive: false) == "Interrupted")
        let live = try #require(runs["LIVE"])
        #expect(live.alive && live.current == "NotesTests/testStep2" && live.place == "mini")
        // The sharing service runs for days. Its tests are its own as long as it is the same process.
        try record("SENT", ["started": processStart + 9000, "launched": processStart, "pid": getpid(), "branch": "",
                            "sender": ["id": "a", "name": "Studio"]], in: folder)
        let sent = try #require(TestRun.load(from: folder).first { $0.id == "SENT" })
        #expect(sent.alive && sent.origin == "From Studio")
        // A process number that now belongs to something started at another time is not this run.
        try record("REUSED", ["started": processStart - 500, "pid": getpid()], in: folder)
        #expect(TestRun.load(from: folder).first { $0.id == "REUSED" }?.alive == false)
    }
}

@Test func cacheStatusNamesBranchesAndDifferences() throws {
    try Workspace.withTemporaryRoot { tmp in
        let fm = FileManager.default
        let root = BuildCache.physical(tmp.root)
        func write(_ text: String, _ path: String) throws {
            let file = root.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        func pins(_ version: String) -> String {
            "{\"pins\":[{\"identity\":\"alpha\",\"state\":{\"revision\":\"1\"}},{\"identity\":\"beta\",\"state\":{\"revision\":\"\(version)\"}}]}"
        }
        let lock = "App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        try write(pins("1"), "main/" + lock)
        for (name, head, version) in [("one", "ref: refs/heads/feature/one\n", "1"), ("two", "ref: refs/heads/two\n", "2"), ("three", "abc\n", "1")] {
            try write(pins(version), "\(name)/" + lock)
            try write("gitdir: \(root.path)/main/.git/worktrees/\(name)\n", "\(name)/.git")
            try write("\(root.path)/\(name)/.git\n", "main/.git/worktrees/\(name)/gitdir")
            try write(head, "main/.git/worktrees/\(name)/HEAD")
        }
        let cache = BuildCache(derived: root.appendingPathComponent("Derived"), storage: CacheStorage(root: root.appendingPathComponent("Cache")), toolchain: nil)
        try fm.createDirectory(at: root.appendingPathComponent("Derived"), withIntermediateDirectories: true)
        let ready = cache.folder(root.appendingPathComponent("three/App.xcodeproj")).appendingPathComponent("SourcePackages")
        try fm.createDirectory(at: ready, withIntermediateDirectories: true)
        let status = try cache.status(root.appendingPathComponent("main/App.xcodeproj"))
        #expect(status.packages == 2 && status.ready == 1)
        #expect(status.worktrees.map(\.name) == ["feature/one", "three", "two"])
        #expect(status.worktrees.map(\.state) == [.waiting, .ready, .differs(["beta"])])
        #expect(status.worktrees[1].prepared != nil)
        cache.storage.countPrepared()
        cache.storage.countPrepared()
        try cache.storage.clear()
        #expect(try cache.storage.usage().prepared == 2)
    }
}

@Test @MainActor func pagesFitTheirWindow() async throws {
    let _ = NSApplication.shared
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let folder = tmp.appendingPathComponent("Runs")
    let now = Date().timeIntervalSince1970
    try record("LIVE", ["started": processStart, "pid": getpid(), "phase": "Testing", "engine": "tart", "branch": "sync-engine",
                        "tests": tests("ppppppppppppppppppr")], in: folder)
    try record("A", ["scheme": "Cascade", "project": "Cascade", "branch": "test-runners", "started": now - 300, "ended": now - 200, "code": 0, "tests": tests("pppppppp")], in: folder)
    try record("B", ["branch": "release-4.2", "host": "mini", "started": now - 2400, "ended": now - 2100, "code": 65,
                     "tests": tests("ppfppppfppppppppppppppppppppppp")], in: folder)
    try record("C", ["scheme": "Fieldnotes", "branch": "search-index", "started": now - 90000, "ended": now - 89900, "code": 130, "stopped": true], in: folder)
    let peers = tmp.appendingPathComponent("Runners")
    try FileManager.default.createDirectory(at: peers, withIntermediateDirectories: true)
    try Data("{\"pin\":\"abc\"}".utf8).write(to: peers.appendingPathComponent("mini.json"))
    let store = RunStore(directory: folder)
    await store.load()
    #expect(store.running.map(\.id) == ["LIVE"] && store.finished.count == 3)
    #expect(store.expected(try #require(store.running.first)) == 31)

    func tree(_ name: String, _ state: BuildCache.Worktree.State, _ days: Double) -> BuildCache.Worktree {
        .init(project: "/src/\(name)", name: name, state: state, prepared: Date(timeIntervalSinceNow: -86400 * days))
    }
    let cache = BuildCacheMonitor(statuses: [
        "/src/Cascade.xcodeproj": .init(packages: 14, worktrees: [tree("pull-requests-page", .ready, 0.01), tree("test-runners", .ready, 0.2), tree("voice-control", .ready, 1)]),
        "/src/Orbit.xcworkspace": .init(packages: 18, worktrees: [tree("onboarding-v2", .ready, 0.3), tree("release-4.2", .differs(["alpha", "beta"]), 0), tree("sync-engine", .ready, 1), tree("tidy-settings", .waiting, 0)])
    ], usage: .init(bytes: 3_435_973_837, snapshots: 3, report: .init(hits: 34, misses: 2, mapped: false), prepared: 12))

    let empty = RunStore(directory: tmp.appendingPathComponent("None")), none = BuildCacheMonitor(statuses: [:], usage: .init())
    let pages: [(String, Dashboard.Page)] = [("empty-cache", .cache), ("empty-mac", .tests(.mac)), ("empty-tart", .tests(.tart)), ("cache", .cache), ("settings", .settings), ("branches", .project("/src/Orbit.xcworkspace")), ("runner", .tests(.mac)), ("tart", .tests(.tart)),
                                             ("watch", .run("LIVE")), ("failed", .run("B"))]
    func disk(_ name: String, mac: Bool = false, ios: Bool = false) -> VMImage {
        .init(name: name + ".nosync", path: "/vm/" + name, bytes: 33_000_000_000, ios: ios, mac: mac, iosTests: ios,
              xcode: "27.3", added: 1_798_000_000)
    }
    let library = VMImages(images: [disk("readonly", mac: true), disk("iOS", ios: true), disk("sequoia-xcode-with-a-long-name")])
    #expect(library.images.map(\.title) == ["macOS", "macOS and iOS", "sequoia-xcode-with-a-long-name"])
    #expect(library.images.map(\.use) == ["macOS tests", "iOS tests", "Not used"])
    let output = ProcessInfo.processInfo.environment["TESTRELAY_PAGES"]
    if let output {
        let renderer = ImageRenderer(content: ScreenArt(tart: true).padding(40).background(.white))
        renderer.scale = 2
        try renderer.nsImage?.tiffRepresentation.flatMap(NSBitmapImageRep.init)?.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: "\(output)/tart-art.png"))
    }
    for (name, page) in pages {
        for (suffix, size, look) in [("", CGSize(width: 1120, height: 740), NSAppearance.Name.aqua), ("-small", CGSize(width: 850, height: 590), .darkAqua)] {
            let view = NSHostingView(rootView: Dashboard(cache: name.hasPrefix("empty") ? none : cache, store: name.hasPrefix("empty") ? empty : store, macs: PairedMacs(directory: peers), library: library, destination: .mac, page: page))
            view.appearance = NSAppearance(named: look)
            view.frame = CGRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            // What the page takes when offered the window. Its preferred size would count a scrolling list in full.
            let taken = NSHostingController(rootView: view.rootView).sizeThatFits(in: size)
            #expect(taken.width <= size.width && taken.height <= size.height, "\(name)\(suffix) \(taken)")
            guard let output else { continue }
            try await Task.sleep(for: .milliseconds(150))
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(output)/\(name)\(suffix).png"))
        }
    }
}

@Test func previewsWaitForTheDesktop() throws {
    func screen(_ gray: CGFloat, logo: Bool = false) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        if logo {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 145, y: 85, width: 30, height: 30))
        }
        return try #require(context.makeImage())
    }
    #expect(try !VMPreview.showsDesktop(screen(0)))
    #expect(try !VMPreview.showsDesktop(screen(0, logo: true)))
    #expect(try VMPreview.showsDesktop(screen(0.5)))
}

@MainActor @Test func theVMFillsFullScreen() throws {
    func corners() throws -> [CGFloat] {
        let image = VMImage(name: "a", path: "/a", bytes: 1, ios: false, mac: true, iosTests: false)
        let view = NSHostingView(rootView: VMScreen(mac: IsolatedMac(), library: VMImages(images: [image]), image: image, open: { _ in }).background(.white))
        view.appearance = NSAppearance(named: .aqua)
        view.frame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let right = rep.pixelsWide - 3, bottom = rep.pixelsHigh - 3
        return try [(2, 2), (right, 2), (2, bottom), (right, bottom)].map { x, y in
            try #require(rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)).brightnessComponent
        }
    }
    #expect(try corners().allSatisfy { $0 < 0.3 })
}
