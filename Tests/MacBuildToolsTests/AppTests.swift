import SwiftUI
import Testing
@testable import MacBuildTools

@Test @MainActor func dashboardLayout() throws {
    let _ = NSApplication.shared
    let view = NSHostingView(rootView: Dashboard(page: .here(.projects)))
    view.frame = CGRect(x: 0, y: 0, width: 850, height: 620)
    view.layoutSubtreeIfNeeded()
    #expect(!view.hasAmbiguousLayout)
    #expect(view.fittingSize.height <= 620)
    if let path = ProcessInfo.processInfo.environment["MBT_PREVIEW"] {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

@Test func agentArguments() throws {
    #expect(try MCP.arguments("mbt_run", ["argv": ["echo", "hello world"]]) == ["run", "--", "echo", "hello world"])
    #expect(throws: Failure.self) { try MCP.arguments("mbt_test", ["scheme": "Demo"]) }
    #expect(throws: Failure.self) { try MCP.arguments("mbt_run", ["argv": ["pwd"], "workspace-only": true]) }
    #expect(throws: Failure.self) { try MCP.arguments("mbt_worker", [:]) }
}

@Test func displayModesAreExclusive() throws {
    #expect(try DisplayPolicy.parse(["--menu-bar"]) == nil)
    #expect(try DisplayPolicy.parse(["--menu-bar", "--dim-display"]) == .dim)
    #expect(throws: Failure.self) { try DisplayPolicy.parse(["--keep-awake", "--dim-display"]) }
    #expect(DisplayPolicy.system.options.isEmpty)
    #expect(DisplayPolicy.computer.options.contains(.idleSystemSleepDisabled))
    #expect(!DisplayPolicy.computer.options.contains(.idleDisplaySleepDisabled))
    #expect(DisplayPolicy.dim.options.contains(.idleDisplaySleepDisabled))
}

@Test func vmSetupMustBeReadyBeforeUse() {
    let absent = TartStatus(supported: true, tart: nil, templateBytes: 123, iosRuntimeBytes: 0,
                            canInstallRuntime: false, issue: nil)
    #expect(!absent.ready)
    let installed = TartStatus(supported: true, tart: "/tart", templateBytes: 123, iosRuntimeBytes: 42,
                               canInstallRuntime: false, issue: nil)
    #expect(installed.ready)
    #expect(installed.subtitle.contains("iOS"))
    let unplaced = TartStatus(supported: true, tart: "/tart", templateBytes: 0, iosRuntimeBytes: 0, canInstallRuntime: false, issue: nil)
    #expect(!unplaced.ready && unplaced.subtitle.contains("folder"))
}

@Test func onlyMacAndTartAreEnvironments() throws {
    try Workspace.withTemporaryRoot { tmp in
        let file = tmp.root.appendingPathComponent("prefs/local-engine")
        #expect(RelayDestination.load(from: file) == .mac)
        try RelayDestination.tart.save(to: file)
        #expect(RelayDestination.allCases == [.mac, .tart])
        #expect(RelayDestination.load(from: file) == .tart)
        try RelayDestination.mac.save(to: file)
        #expect(RelayDestination.load(from: file) == .mac)
    }
}

@Test func clonePathsStayRelative() throws {
    try Workspace.withTemporaryRoot { tmp in
        let home = tmp.root.resolvingSymlinksInPath()
        let base = home.appendingPathComponent("private/settings")
        let local = ClonePaths(base: base, home: home)
        let root = home.appendingPathComponent("Example files")
        let item = root.appendingPathComponent("one.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("example".utf8).write(to: item)
        let items = try local.adding([item, item], to: [])
        #expect(items == ["Example files/one.txt"])
        try local.save(items, replacing: [])
        #expect(try local.read() == items)
        #expect(throws: Failure.self) { try local.adding([root], to: items) }
        #expect(throws: Failure.self) { try local.adding([home, base], to: []) }
        #expect(throws: Failure.self) { try local.adding([base.deletingLastPathComponent()], to: []) }
        #expect(throws: Failure.self) { try local.save([], replacing: []) }
        try local.save([], replacing: items)
        #expect(try Data(contentsOf: item) == Data("example".utf8))
    }
}

@Test func disposableLocationPreviewsFollowDerivedData() throws {
    let entries = RunnerLocations.groups.flatMap(\.1)
    let derived = try #require(entries.first { $0.id == "derived" })
    let products = try #require(entries.first { $0.id == "products" })
    let sessions = try #require(entries.first { $0.id == "sessions" })
    #expect(RunnerLocations.localPath(derived, [:]) == "Test run/DerivedData")
    #expect(RunnerLocations.localPath(products, [:]) == "Test run/DerivedData/Build/Products")
    #expect(RunnerLocations.localPath(sessions, [:]).contains("/Local/Sessions.noindex/<test-run-id>"))
    var overrides = ["derived": "/Volumes/Build"]
    #expect(RunnerLocations.localPath(products, overrides) == "/Volumes/Build/<test-run-id>/DerivedData/Build/Products")
    overrides["derived"] = RunnerLocations.removed
    overrides["sessions"] = RunnerLocations.removed
    #expect(RunnerLocations.localPath(products, overrides) == "Test run/DerivedData/Build/Products")
    #expect(RunnerLocations.localPath(sessions, overrides) == RunnerLocations.localPath(sessions, [:]))
    overrides["products"] = "/Volumes/Products"
    #expect(RunnerLocations.localPath(products, overrides) == "/Volumes/Products/<test-run-id>/Products")
}

@Test @MainActor func updatesRequireTheSignedReleaseFeed() {
    var info: [String: Any] = [
        "SUFeedURL": "https://github.com/alexcding/mac-build-tools/releases/latest/download/appcast.xml",
        "SUPublicEDKey": Data(repeating: 1, count: 32).base64EncodedString(),
        "SURequireSignedFeed": true, "SUVerifyUpdateBeforeExtraction": true
    ]
    #expect(AppUpdater.configured(info))
    for key in info.keys {
        var missing = info
        missing.removeValue(forKey: key)
        #expect(!AppUpdater.configured(missing))
    }
    info["SUPublicEDKey"] = "bad"
    #expect(!AppUpdater.configured(info))
}

@Test func earlierSettingsComeAlongOnce() throws {
    let new = "macbuildtools-tests-new", old = "macbuildtools-tests-old", defaults = UserDefaults.standard
    for name in [new, old] { forget(name) }
    defer { for name in [new, old] { forget(name) } }
    defaults.setPersistentDomain(["cacheProjects": ["/a"], "displayPolicy": "dim"], forName: old)
    defaults.setPersistentDomain(["displayPolicy": "system"], forName: new)
    AppSettings.moveSettings(id: new, earlier: old)
    #expect(defaults.persistentDomain(forName: new)?["displayPolicy"] as? String == "system")
    #expect(defaults.persistentDomain(forName: new)?["cacheProjects"] as? [String] == ["/a"])
    #expect(defaults.persistentDomain(forName: old)?.isEmpty != false)
    // 0.3.5 had them already: what was taken out since does not come back.
    defaults.setPersistentDomain(["cacheProjects": ["/a"]], forName: old)
    defaults.setPersistentDomain(["movedSettings": true, "acceptsWork": ["mac"]], forName: new)
    AppSettings.moveSettings(id: new, earlier: old)
    #expect(defaults.persistentDomain(forName: new)?.keys.sorted() == ["acceptsWork"])
}

@Test func earlierFoldersMoveWholeAndNothingIsLost() throws {
    try Workspace.withTemporaryRoot { fixture in
        let files = FileManager.default, home = fixture.root.appendingPathComponent("person"), library = home.appendingPathComponent("Library")
        func put(_ path: String, _ text: String) throws {
            let file = home.appendingPathComponent(path)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        func text(_ path: String) -> String? { try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) }
        AppSettings.moveFolders(in: home)
        #expect(!files.fileExists(atPath: library.path))
        let old = library.path + "/Developer/TestRelay/Results/run-1", new = library.path + "/Developer/MacBuildTools/Results/run-1"
        try put("Library/Application Support/TestRelay/Network/Runners/mini.json", "{\"token\": \"secret\"}")
        try put("Library/Application Support/TestRelay/Network/Runs/1.json", "{\"result\": \"\(old)\"}")
        try put("Library/Application Support/TestRelay/Network/Host/pending-folders-1.json", "[{\"path\": \"\(library.path)/Application Support/TestRelay/Network/x\"}]")
        try put("Library/Developer/TestRelay/Results/run-1/a", "result")
        try put("Library/Caches/org.testrelay.desktop/BuildCache-v1/b", "cache")
        // The system makes this one for the new bundle ID by itself.
        try put("Library/Caches/com.alexcding.macbuildtools/system", "system")
        try put("Documents/TestRelay/VMs/readonly.nosync/config.json", "image")
        AppSettings.moveFolders(in: home)
        AppSettings.moveFolders(in: home)
        let base = "Library/Application Support/MacBuildTools/"
        #expect(text(base + "Network/Runners/mini.json") == "{\"token\": \"secret\"}")
        #expect(text(base + "Network/Runs/1.json") == "{\"result\": \"\(new)\"}")
        #expect(text(base + "Network/Host/pending-folders-1.json")?.contains("/MacBuildTools/Network/x") == true)
        #expect(text("Library/Developer/MacBuildTools/Results/run-1/a") == "result")
        #expect(text("Library/Caches/com.alexcding.macbuildtools/BuildCache-v1/b") == "cache")
        #expect(text("Library/Caches/com.alexcding.macbuildtools/system") == "system")
        // The images stay where they are, as the chosen folder.
        #expect(text("Documents/TestRelay/VMs/readonly.nosync/config.json") == "image")
        #expect(GuestDisk.library(chosen: home.appendingPathComponent(base + "vm-folder"))?.path == home.path + "/Documents/TestRelay/VMs")
        for gone in ["Application Support/TestRelay", "Developer/TestRelay", "Caches/org.testrelay.desktop"] {
            #expect(!files.fileExists(atPath: library.appendingPathComponent(gone).path))
        }
    }
}

/// Empties a test's settings. Their file stays, so each test always uses the same name.
func forget(_ name: String) { UserDefaults.standard.removePersistentDomain(forName: name) }
