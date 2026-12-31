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

    try record("OPEN", ["kind": "app", "opened": true, "scheme": "Cascade", "path": "/src/fix-sidebar/Cascade.xcodeproj", "branch": "fix-sidebar", "host": "mini",
                        "started": processStart, "pid": getpid(), "phase": "Open"], in: folder)
    try record("BUILD", ["kind": "app", "scheme": "Cascade", "path": "/src/Cascade.xcodeproj", "host": "mini",
                         "started": processStart, "pid": getpid(), "phase": "Building", "now": "Compiling Cascade"], in: folder)
    await store.load()
    // The live window is a file the run replaces.
    let window = NSImage(size: NSSize(width: 1200, height: 760), flipped: false) { NSColor.systemTeal.setFill(); $0.fill(); return true }
    try window.tiffRepresentation.flatMap(NSBitmapImageRep.init)?.representation(using: .jpeg, properties: [:])?.write(to: folder.appendingPathComponent("OPEN.jpg"))
    let sent = RemoteProjects(defaults: nil, projects: [
        .init(path: "/src/Cascade.xcodeproj", worktree: "/src/fix-sidebar/Cascade.xcodeproj", scheme: "Cascade", server: "mini"),
        .init(path: "/src/Orbit.xcworkspace")
    ], choices: [
        "/src/Cascade.xcodeproj": .init(places: [.init(path: "/src/Cascade.xcodeproj", branch: "main"), .init(path: "/src/fix-sidebar/Cascade.xcodeproj", branch: "fix-sidebar")], schemes: ["Cascade", "CascadeUI"]),
        "/src/Orbit.xcworkspace": .init(places: [.init(path: "/src/Orbit.xcworkspace", branch: "main")], schemes: ["Orbit"])
    ])
    let noProjects = RemoteProjects(defaults: nil)

    let empty = RunStore(directory: tmp.appendingPathComponent("None")), none = BuildCacheMonitor(statuses: [:], usage: .init())
    let pages: [(String, Dashboard.Page)] = [("empty-mini", .mac("mini", .projects)), ("mini", .mac("mini", .projects)), ("mini-cache", .mac("mini", .cache)), ("mini-tart", .mac("mini", .tart)),
                                             ("mini-tester", .mac("mini", .cache)), ("app-open", .run("OPEN")), ("app-building", .run("BUILD")),
                                             ("empty-mac", .here(.projects)), ("mac", .here(.projects)), ("empty-cache", .here(.cache)), ("cache", .here(.cache)),
                                             ("empty-tart", .here(.tart)), ("tart", .here(.tart)), ("settings", .settings), ("branches", .project("/src/Orbit.xcworkspace")),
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
    var opened: [Dashboard.Page?] = []
    let bar = MenuBar(desktop: VirtualDesktop(), sent: .init(macs: PairedMacs(directory: peers), store: store, cache: cache),
                      running: { store.running }, show: { opened.append($0) }, open: {})
    bar.menuNeedsUpdate(bar.menu)
    for index in [0, 3] { bar.menu.performActionForItem(at: index) }
    #expect(opened == [.here(.projects), .mac("mini", .projects)])
    #expect(bar.menu.items.prefix(6).map(\.title) == ["This Mac", "Build Cache", "", "mini", "Cascade", "Cascade"] && bar.menu.items.last?.title == "Quit")
    let rows = bar.menu.items.compactMap { $0.view as? ProjectRow }
    #expect(rows.map(\.titles) == [["Show Window", "Stop"], ["Show Window", "Stop"]])
    // One from another branch has a row of its own in the window.
    #expect(sent.others(store.running, on: "mini", beside: sent.projects).map(\.id) == ["BUILD"])
    if let output = ProcessInfo.processInfo.environment["TESTRELAY_PAGES"] {
        for (index, row) in rows.enumerated() {
            row.layoutSubtreeIfNeeded()
            let rep = try #require(row.bitmapImageRepForCachingDisplay(in: row.bounds))
            row.cacheDisplay(in: row.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(output)/row\(index).png"))
        }
    }
    let unset = MenuBar(desktop: VirtualDesktop(), sent: .init(macs: PairedMacs(directory: peers), store: store, cache: none), running: { [] }, open: {})
    unset.menuNeedsUpdate(unset.menu)
    #expect(unset.menu.items.prefix(4).map(\.title) == ["This Mac", "Build Cache", "", "mini"])
    for (name, page) in pages {
        for (suffix, size, look) in [("", CGSize(width: 1120, height: 740), NSAppearance.Name.aqua), ("-small", CGSize(width: 850, height: 590), .darkAqua)] {
            let view = NSHostingView(rootView: Dashboard(cache: name.hasPrefix("empty") ? none : cache, store: name.hasPrefix("empty") ? empty : store, macs: PairedMacs(directory: peers), library: name.hasPrefix("empty") ? VMImages(images: []) : library, projects: name.hasPrefix("empty") ? noProjects : sent, reports: ["mini": try report(name == "mini-tester" ? "tester" : "admin")], page: page))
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

/// A page taller than the window is centred in it, which cuts off its title.
@Test @MainActor func tabsStayInTheWindow() async throws {
    let _ = NSApplication.shared
    let none = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let request = PageRequest()
    let host = NSHostingController(rootView: Dashboard(cache: BuildCacheMonitor(statuses: [:], usage: .init()), store: RunStore(directory: none), macs: PairedMacs(directory: none),
                                                       library: VMImages(images: []), projects: RemoteProjects(defaults: nil), request: request))
    let window = NSWindow(contentViewController: host)
    window.isReleasedWhenClosed = false
    window.titlebarAppearsTransparent = true
    window.styleMask.insert(.fullSizeContentView)
    window.setContentSize(NSSize(width: 1120, height: 740))
    func scrolls(_ view: NSView) -> [NSRect] { (view is NSScrollView ? [view.convert(view.bounds, to: nil)] : []) + view.subviews.flatMap(scrolls) }
    for tab in [MacTab.projects, .tart, .cache] {
        request.page = .here(tab)
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutSubtreeIfNeeded()
        let places = scrolls(host.view)
        #expect(places.count > 1 && places.allSatisfy { host.view.bounds.contains($0) }, "\(tab) \(places)")
        guard let output = ProcessInfo.processInfo.environment["TESTRELAY_PAGES"] else { continue }
        let rep = try #require(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(output)/window-\(tab).png"))
    }
}

private func report(_ role: String) throws -> HostReport {
    let now = Date().timeIntervalSince1970
    let value: [String: Any] = [
        "role": role, "environments": ["mac", "tart"], "name": "ignored", "version": 1,
        "options": ["runs": 4, "jobs": 3, "mirror": true, "cache": false, "storageGB": 20, "wait": true],
        "machine": ["chip": "Apple M4", "model": "Mac16,10", "cores": 10, "memory": 17_179_869_184, "memoryFree": 1_200_000_000, "macOS": "27.3",
                    "xcode": "27.3", "disk": 494_000_000_000, "diskFree": 121_000_000_000, "load": 3.4, "started": now - 500_000, "build": ""],
        "active": [["state": "Testing", "engine": "mac", "yours": true]], "app": ["version": "0.3.3", "display": "computer", "login": "on"],
        "images": [["name": "macOS", "bytes": 33_000_000_000, "ready": true], ["name": "iOS", "bytes": 0, "ready": false]],
        "storage": ["bytes": 3_100_000_000, "projects": 1],
        "runs": [["scheme": "Cascade", "engine": "mac", "phase": "Testing", "started": now - 60, "ended": NSNull(), "code": NSNull(), "stopped": false, "passed": 12, "failed": 0],
                 ["scheme": "Orbit", "engine": "tart", "phase": "Finished", "started": now - 4000, "ended": now - 3600, "code": 65, "stopped": false, "passed": 40, "failed": 2]]
    ].merging(role == "admin" ? ["changes": [["at": now - 90, "who": "Studio", "what": "jobs = 3, cache = off"]]] : [:]) { $1 }
    return try JSONDecoder().decode(HostReport.self, from: JSONSerialization.data(withJSONObject: value))
}

@Test @MainActor func testsGoToTheServerSwitchedOn() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let peers = root.appendingPathComponent("Runners"), file = root.appendingPathComponent("default-server")
    try FileManager.default.createDirectory(at: peers, withIntermediateDirectories: true)
    for name in ["mini", "studio"] { try Data("{\"pin\":\"abc\"}".utf8).write(to: peers.appendingPathComponent(name + ".json")) }
    let macs = PairedMacs(directory: peers)
    #expect(macs.chosen == nil)
    macs.choose("mini")
    macs.choose("studio")
    #expect(try macs.chosen == "studio" && String(contentsOf: file, encoding: .utf8) == "studio")
    macs.choose(nil)
    #expect(macs.chosen == nil && !FileManager.default.fileExists(atPath: file.path))
}

@Test func onlyTheRunsOwnWindowsAreInAPicture() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let real = try #require(realpath(folder.path, nil).map { p in defer { free(p) }; return String(cString: p) })
    #expect(AppPicture.inside(real + "/App.app/Contents/MacOS/App", folder.path))
    #expect(!AppPicture.inside(real + "-other/App", folder.path) && !AppPicture.inside("/usr/bin/true", folder.path))
    #expect(!AppPicture.inside(nil, folder.path) && !AppPicture.inside("/usr/bin/true", "/"))
    #expect(AppPicture.executable(getpid()) != nil)
    let screens = [CGRect(x: 0, y: 0, width: 1000, height: 800), CGRect(x: 1000, y: 0, width: 1000, height: 800)]
    let two = try #require(AppPicture.area([CGRect(x: 1100, y: 50, width: 300, height: 200), CGRect(x: 1300, y: 100, width: 300, height: 300)], displays: screens))
    #expect(two.display == 1 && two.rect == CGRect(x: 100, y: 50, width: 500, height: 350))
    #expect(AppPicture.area([], displays: screens) == nil)
}

@Test func reportsKeepWorkingAcrossVersions() throws {
    #expect(try report("admin").manages && !report("tester").manages)
    #expect(try report("tester").changes == nil)
    #expect(RunnerRole(rawValue: "owner") == nil)
    let bare = try JSONDecoder().decode(HostReport.self, from: Data(#"{"role":"viewer","options":{"jobs":4,"later":1},"environments":["mac"],"machine":{}}"#.utf8))
    #expect(bare.options.jobs == 4 && bare.options.cache && bare.runs.isEmpty && bare.storage == nil)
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
