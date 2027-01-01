import SwiftUI
import Testing
@testable import MacBuildTools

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
    try record("B", ["branch": "release-4.2", "host": "mini", "repository": "orbit", "path": tmp.path + "/Orbit.xcodeproj", "root": tmp.path, "started": now - 2400, "ended": now - 2100, "code": 65,
                     "tests": tests("ppfppppfppppppppppppppppppppppp")], in: folder)
    try record("C", ["scheme": "Fieldnotes", "branch": "search-index", "started": now - 90000, "ended": now - 89900, "code": 130, "stopped": true], in: folder)
    let peers = tmp.appendingPathComponent("Runners")
    try FileManager.default.createDirectory(at: peers, withIntermediateDirectories: true)
    try Data("{\"pin\":\"abc\"}".utf8).write(to: peers.appendingPathComponent("mini.json"))
    try record("D", ["scheme": "Fieldnotes", "host": "mini", "repository": "notes", "started": now - 9000, "ended": now - 8900, "code": 0, "tests": tests(String(repeating: "p", count: 214))], in: folder)
    func work(_ on: Bool, _ projects: String) throws -> PairedMacs {
        let base = tmp.appendingPathComponent(UUID().uuidString), folder = base.appendingPathComponent("Runners")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: peers, to: folder)
        try Data("{\"on\":\(on),\"host\":\"mini\",\"projects\":{\(projects)}}".utf8).write(to: base.appendingPathComponent("agents.json"))
        return PairedMacs(directory: folder)
    }
    let used = try work(true, #""cascade":{"name":"Cascade","path":"/src/Cascade"},"orbit":{"name":"Orbit","path":"/src/Orbit","apps":false},"notes":{"name":"Fieldnotes","path":"/src/Fieldnotes"},"new":{"name":"Tiny","path":"/src/Tiny"}"#)
    let fresh = try work(true, ""), off = try work(false, ""), alone = PairedMacs(directory: tmp.appendingPathComponent("Nobody"))
    let store = RunStore(directory: folder)
    await store.load()
    #expect(store.running.map(\.id) == ["LIVE"] && store.finished.count == 4)
    #expect(store.expected(try #require(store.running.first)) == 31)

    func tree(_ name: String, _ state: BuildCache.Worktree.State, _ days: Double) -> BuildCache.Worktree {
        .init(project: "/src/\(name)", name: name, state: state, prepared: Date(timeIntervalSinceNow: -86400 * days))
    }
    let cache = BuildCacheMonitor(statuses: [
        "/src/Cascade.xcodeproj": .init(packages: 14, worktrees: [tree("pull-requests-page", .ready, 0.01), tree("test-runners", .ready, 0.2), tree("voice-control", .ready, 1)]),
        "/src/Orbit.xcworkspace": .init(packages: 18, worktrees: [tree("onboarding-v2", .ready, 0.3), tree("release-4.2", .differs(["alpha", "beta"]), 0), tree("sync-engine", .ready, 1), tree("tidy-settings", .waiting, 0)])
    ], usage: .init(bytes: 3_435_973_837, snapshots: 3, report: .init(hits: 34, misses: 2, mapped: false), prepared: 12))

    try record("OPEN", ["kind": "app", "opened": true, "repository": "cascade", "scheme": "Cascade", "path": "/src/fix-sidebar/Cascade.xcodeproj", "branch": "fix-sidebar", "host": "mini",
                        "started": processStart, "pid": getpid(), "phase": "Open", "device": "iPhone 17", "sent": 26_000_000, "steps": steps("Copying", 3, "Running", 1, "Queued", 1, "Copying", 2, "Building", 288, "Open", 0)], in: folder)
    try record("BUILD", ["kind": "app", "scheme": "Tiny", "path": "/src/Tiny.xcodeproj", "host": "mini", "repository": "new",
                         "started": processStart, "pid": getpid(), "phase": "Building", "now": "Compiling Cascade", "sent": 120_000, "steps": steps("Copying", 2, "Queued", 31, "Building", 0)], in: folder)
    await store.load()
    // The live window is a file the run replaces.
    let window = NSImage(size: NSSize(width: 1200, height: 760), flipped: false) { NSColor.systemTeal.setFill(); $0.fill(); return true }
    try window.tiffRepresentation.flatMap(NSBitmapImageRep.init)?.representation(using: .jpeg, properties: [:])?.write(to: folder.appendingPathComponent("OPEN.jpg"))
    let empty = RunStore(directory: tmp.appendingPathComponent("None")), none = BuildCacheMonitor(statuses: [:], usage: .init())
    let serving = NetworkRunner()
    serving.clients = [.init(id: "a", name: "MacBook Air", state: "Testing", role: "tester"), .init(id: "b", name: "Studio", state: "Ready", role: "admin")]
    serving.address = "studio.local:1"
    try record("GOT", ["scheme": "Cascade", "started": processStart, "pid": getpid(), "phase": "Testing", "tests": tests("pppr"), "sender": ["id": "a", "name": "MacBook Air"]], in: folder)
    await store.load()
    let pages: [(String, Dashboard.Page?, PairedMacs, NetworkRunner)] = [
        ("welcome", nil, alone, NetworkRunner()), ("serving", nil, alone, serving), ("serving-run", .run("GOT"), alone, serving),
        ("first", nil, fresh, NetworkRunner()), ("first-off", nil, off, NetworkRunner()),
        ("app-open", .project("cascade"), used, NetworkRunner()), ("app-building", .project("new"), used, NetworkRunner()),
        ("failed", .project("orbit"), used, NetworkRunner()), ("passed", .project("notes"), used, NetworkRunner()),
        ("empty-cache", .cache(nil), fresh, NetworkRunner()), ("cache", .cache(nil), used, NetworkRunner()), ("mini-cache", .cache("mini"), used, NetworkRunner()),
        ("mini-tester", .cache("mini"), used, NetworkRunner()), ("mini-tart", .tart("mini"), used, NetworkRunner()),
        ("empty-tart", .tart(nil), fresh, NetworkRunner()), ("tart", .tart(nil), used, NetworkRunner()),
        ("settings", .settings, used, NetworkRunner()), ("settings-serving", .settings, alone, serving),
        ("both", .run("GOT"), used, serving), ("branches", .branches("/src/Orbit.xcworkspace"), used, NetworkRunner()), ("watch", .run("LIVE"), used, NetworkRunner())]
    func disk(_ name: String, mac: Bool = false, ios: Bool = false) -> VMImage {
        .init(name: name + ".nosync", path: "/vm/" + name, bytes: 33_000_000_000, ios: ios, mac: mac, iosTests: ios,
              xcode: "27.3", added: 1_798_000_000)
    }
    let library = VMImages(images: [disk("readonly", mac: true), disk("iOS", ios: true), disk("sequoia-xcode-with-a-long-name")])
    #expect(library.images.map(\.title) == ["macOS", "macOS and iOS", "sequoia-xcode-with-a-long-name"])
    #expect(library.images.map(\.use) == ["macOS tests", "iOS tests", "Not used"])
    let output = ProcessInfo.processInfo.environment["MBT_PAGES"]
    if let output {
        let renderer = ImageRenderer(content: ScreenArt(tart: true).padding(40).background(.white))
        renderer.scale = 2
        try renderer.nsImage?.tiffRepresentation.flatMap(NSBitmapImageRep.init)?.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: "\(output)/tart-art.png"))
    }
    var opened: [Dashboard.Page?] = [], apps: [String] = []
    let bar = MenuBar(desktop: VirtualDesktop(), sent: .init(macs: used, store: store, cache: cache), running: { store.running.filter { $0.sender == nil } }, show: { opened.append($0) }, app: { run, _ in apps.append(run.scheme) }, open: {})
    bar.menuNeedsUpdate(bar.menu)
    #expect(bar.menu.items.prefix(6).map(\.title) == ["Use mini", "", "Cascade", "Fieldnotes", "Orbit", "Tiny"])
    #expect(bar.menu.items.suffix(3).map(\.title) == ["Open Window", "Settings…", "Quit"])
    bar.menu.performActionForItem(at: bar.menu.items.count - 2)
    #expect(opened == [.settings])
    let rows = bar.menu.items.compactMap { $0.view as? ProjectRow }
    #expect(rows.map(\.titles) == [["More"], ["More"], ["More"], ["More"]])
    // An open app comes by itself. One that is not open yet, and tests, have their page.
    rows.forEach { $0.open() }
    #expect(apps == ["Cascade"] && opened.dropFirst() == [.project("notes"), .project("orbit"), .project("new")])
    #expect((bar.menu.items[0].view as? UseItem)?.toggle.state == .on)
    #expect(bar.choices(used).map(\.state) == [.on, .off, .on, .on] && bar.choices(off).map(\.state) == [.on, .off, .off, .off])
    #expect(bar.menu.items.filter { $0.title == "Cascade" }.count == 1)
    let both = MenuBar(desktop: VirtualDesktop(), sent: .init(macs: used, store: store, cache: cache), running: { store.running.filter { $0.id == "GOT" } }, open: {})
    both.menuNeedsUpdate(both.menu)
    #expect(both.menu.items.compactMap { $0.view as? ProjectRow }.map(\.titles).last == [])
    let list = SentProject.list(used, store)
    #expect(bar.options(list[2], used).map(\.state) == [.on, .off] && bar.options(list[0], used).first?.title == "Stop")
    if let output {
        for (index, view) in bar.menu.items.compactMap(\.view).enumerated() {
            view.appearance = NSAppearance(named: .aqua)
            view.layoutSubtreeIfNeeded()
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(output)/row\(index).png"))
        }
    }
    let unset = MenuBar(desktop: VirtualDesktop(), sent: .init(macs: alone, store: store, cache: none), running: { [] }, open: {})
    unset.menuNeedsUpdate(unset.menu)
    #expect(unset.menu.items.first?.title == "Add a Mac…")
    for (name, page, macs, runner) in pages {
        for (suffix, size, look) in [("", CGSize(width: 1120, height: 740), NSAppearance.Name.aqua), ("-small", CGSize(width: 850, height: 590), .darkAqua)] {
            let view = NSHostingView(rootView: Dashboard(runner: runner, cache: name.hasPrefix("empty") ? none : cache, store: name.hasPrefix("empty") ? empty : store, macs: macs, library: name.hasPrefix("empty") ? VMImages(images: [], folder: nil) : library, reports: ["mini": try report(name == "mini-tester" ? "tester" : "admin")], page: page))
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
                                                       library: VMImages(images: []), request: request))
    let window = NSWindow(contentViewController: host)
    window.isReleasedWhenClosed = false
    window.titlebarAppearsTransparent = true
    window.styleMask.insert(.fullSizeContentView)
    window.setContentSize(NSSize(width: 1120, height: 740))
    func scrolls(_ view: NSView) -> [NSRect] { (view is NSScrollView ? [view.convert(view.bounds, to: nil)] : []) + view.subviews.flatMap(scrolls) }
    for (tab, page) in [("home", Dashboard.Page.home), ("tart", .tart(nil)), ("cache", .cache(nil)), ("settings", .settings)] {
        request.page = page
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutSubtreeIfNeeded()
        let places = scrolls(host.view)
        #expect((tab == "home" || !places.isEmpty) && places.allSatisfy { host.view.bounds.contains($0) }, "\(tab) \(places)")
        guard let output = ProcessInfo.processInfo.environment["MBT_PAGES"] else { continue }
        let rep = try #require(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(output)/window-\(tab).png"))
    }
}

/// Phases and how long each took, up to now.
private func steps(_ parts: Any...) -> [[String: Any]] {
    let pairs = stride(from: 0, to: parts.count, by: 2).map { (parts[$0] as! String, Double(parts[$0 + 1] as! Int)) }
    var at = Date().timeIntervalSince1970 - pairs.reduce(0) { $0 + $1.1 }
    return pairs.map { name, seconds in defer { at += seconds }; return ["name": name, "at": at] }
}

@Test @MainActor func anAppsPageTellsHowItGotThere() throws {
    func stages(_ more: [String: Any], alive: Bool) throws -> [String] {
        let data: [String: Any] = ["id": "X", "kind": "app", "pid": 1, "project": "Subs", "scheme": "Subs", "path": "/a", "branch": "main", "host": "mini", "phase": "Open", "started": 0, "tests": []].merging(more) { $1 }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return AppStage.list(try decoder.decode(TestRun.self, from: JSONSerialization.data(withJSONObject: data)), alive: alive).map { "\($0.text), \($0.state), \($0.seconds.map { Int($0.rounded()) } ?? -1)" }
    }
    #expect(try stages(["opened": true, "sent": 1_000_000, "steps": steps("Copying", 3, "Running", 1, "Queued", 1, "Copying", 2, "Building", 60, "Open", 9)], alive: true)
            == ["Sent 1 MB of changes, done, 6", "Built Subs, done, 60"])
    #expect(try stages(["phase": "Queued", "steps": steps("Copying", 3, "Queued", 5)], alive: true) == ["Sent the project, done, 3", "Waiting for its turn, going, -1"])
    #expect(try stages(["phase": "Finished", "code": 65, "ended": Date().timeIntervalSince1970, "steps": steps("Copying", 3, "Building", 20, "Finished", 0)], alive: false)
            == ["Sent the project, done, 3", "Building Subs, failed, 20"])
    #expect(try stages([:], alive: false).isEmpty, "a run from before this")

    let stats = AppVideoStats(), now = Date()
    stats.picture(1000, at: now)
    stats.input(at: now.addingTimeInterval(0.05))
    stats.picture(1000, at: now.addingTimeInterval(0.06))
    stats.second()
    #expect(stats.pictures == 2 && stats.bytes == 2000 && stats.delay == nil, "a picture that was moving says nothing of a click")
    stats.input(at: now.addingTimeInterval(1))
    stats.picture(500, at: now.addingTimeInterval(1.04))
    stats.second()
    #expect(stats.pictures == 1 && abs((stats.delay ?? 0) - 0.04) < 0.001)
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

@Test @MainActor func oneChoiceSaysWhereTestsRun() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let peers = root.appendingPathComponent("Runners")
    try FileManager.default.createDirectory(at: peers, withIntermediateDirectories: true)
    try Data("{\"pin\":\"abc\"}".utf8).write(to: peers.appendingPathComponent("mini.json"))
    let macs = PairedMacs(directory: peers)
    #expect(!macs.on && macs.used?.id == "mini")
    for (name, expected) in [("mini\n", "mini"), ("gone", nil)] as [(String, String?)] {
        try name.write(to: root.appendingPathComponent("agents-host"), atomically: true, encoding: .utf8)
        macs.reload()
        #expect((macs.on ? macs.used?.id : nil) == expected)
    }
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

/// Every switch and choice, pressed as in the menu, down to the files Claude reads. MBT_TEST_HOME is an empty folder that stands in for the home folder.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MBT_TEST_HOME"] != nil))
@MainActor func theMenusSwitchChangesTheAgentsOwnFiles() async throws {
    let home = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MBT_TEST_HOME"]))
    try #require(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    for name in ["HOME", "CFFIXED_USER_HOME"] { setenv(name, home.path, 1) }
    let base = home.appendingPathComponent("Library/Application Support/MacBuildTools/Network"), peers = base.appendingPathComponent("Runners")
    for folder in [peers, home.appendingPathComponent(".claude")] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data("{\"pin\":\"\(String(repeating: "a", count: 64))\",\"host\":\"127.0.0.1\",\"port\":9,\"id\":\"i\",\"token\":\"t\"}".utf8).write(to: peers.appendingPathComponent("mini.json"))
    let project = String(repeating: "b", count: 32)
    try Data("{\"projects\":{\"\(project)\":{\"name\":\"Orbit\",\"path\":\"/src/Orbit\"}}}".utf8).write(to: base.appendingPathComponent("agents.json"))
    let settings = home.appendingPathComponent(".claude/settings.json"), skill = home.appendingPathComponent(".claude/skills/mac-build-tools/SKILL.md")
    try Data("{\"model\":\"x\"}".utf8).write(to: settings)
    let macs = PairedMacs(directory: peers), store = RunStore(directory: base.appendingPathComponent("Runs"))
    await store.load()
    let bar = MenuBar(desktop: VirtualDesktop(), sent: .init(macs: macs, store: store, cache: BuildCacheMonitor()), running: { [] }, open: {})
    func settled() async throws {
        for _ in 0..<200 where macs.changing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!macs.changing && macs.problem.isEmpty, "\(macs.problem)")
        bar.menuNeedsUpdate(bar.menu)
    }
    func press(_ items: [NSMenuItem], _ title: String) async throws {
        let item = try #require(items.first { $0.title == title })
        NSApplication.shared.sendAction(try #require(item.action), to: item.target, from: item)
        try await settled()
    }
    func flip() async throws { try #require(bar.menu.items[0].view as? UseItem).toggle.performClick(nil); try await settled() }
    func hooked() throws -> Bool { try String(contentsOf: settings, encoding: .utf8).contains("mac-build-tools") || FileManager.default.fileExists(atPath: skill.path) }
    func row() throws -> SentProject { try #require(SentProject.list(macs, store).first) }
    bar.menuNeedsUpdate(bar.menu)
    #expect(try !macs.on && !hooked())
    try await flip()
    #expect(try macs.on && hooked() && macs.kinds == "Tests and apps")
    try await press(bar.choices(macs), "Apps")
    #expect(macs.on && macs.kinds == "Tests")
    try await press(bar.options(row(), macs), "Run tests on mini")
    #expect(try !row().tests && String(contentsOf: skill, encoding: .utf8).contains("/src/Orbit"))
    try await press(bar.choices(macs), "Tests")
    #expect(try !macs.on && !hooked())
    try await press(bar.choices(macs), "Apps")
    #expect(try macs.on && hooked() && macs.kinds == "Apps")
    // The other Mac does not answer, which is said although the project is gone.
    macs.remove(project)
    for _ in 0..<200 where macs.changing { try await Task.sleep(for: .milliseconds(50)) }
    #expect(SentProject.list(macs, store).isEmpty && macs.problem.contains("copy on mini could not be deleted"))
    bar.menuNeedsUpdate(bar.menu)
    try await flip()
    #expect(try !macs.on && !hooked() && String(contentsOf: settings, encoding: .utf8).contains("model"))
}
