import SwiftUI
import Testing
@testable import testrelay

@Test @MainActor func dashboardLayout() throws {
    let _ = NSApplication.shared
    let view = NSHostingView(rootView: Dashboard(page: .here(.projects)))
    view.frame = CGRect(x: 0, y: 0, width: 850, height: 620)
    view.layoutSubtreeIfNeeded()
    #expect(!view.hasAmbiguousLayout)
    #expect(view.fittingSize.height <= 620)
    if let path = ProcessInfo.processInfo.environment["TESTRELAY_PREVIEW"] {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

@Test func agentArguments() throws {
    #expect(try MCP.arguments("testrelay_run", ["argv": ["echo", "hello world"]]) == ["run", "--", "echo", "hello world"])
    #expect(throws: Failure.self) { try MCP.arguments("testrelay_test", ["scheme": "Demo"]) }
    #expect(throws: Failure.self) { try MCP.arguments("testrelay_run", ["argv": ["pwd"], "workspace-only": true]) }
    #expect(throws: Failure.self) { try MCP.arguments("testrelay_worker", [:]) }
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
        "SUFeedURL": "https://github.com/alexcding/mac-test-relay/releases/latest/download/appcast.xml",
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

@Test func settingsComeAlongToTheNewBundleID() throws {
    let new = "testrelay-tests-new", old = "testrelay-tests-old", defaults = UserDefaults.standard
    for name in [new, old] { forget(name) }
    defer { for name in [new, old] { forget(name) } }
    defaults.setPersistentDomain(["cacheProjects": ["/a"], "displayPolicy": "dim"], forName: old)
    #expect(AppSettings.saved(id: new, earlier: old)["displayPolicy"] as? String == "dim")
    // Another app of this code, as a test's, moves nothing.
    AppSettings.move(id: new, earlier: old, app: "someone.else")
    #expect(defaults.persistentDomain(forName: new) == nil)
    defaults.setPersistentDomain(["displayPolicy": "system"], forName: new)
    AppSettings.move(id: new, earlier: old, app: new)
    var now = AppSettings.saved(id: new, earlier: old)
    #expect(now["displayPolicy"] as? String == "system" && now["cacheProjects"] as? [String] == ["/a"])
    // Once: what is taken out later does not come back.
    now["cacheProjects"] = nil
    defaults.setPersistentDomain(now, forName: new)
    AppSettings.move(id: new, earlier: old, app: new)
    #expect(AppSettings.saved(id: new, earlier: old)["cacheProjects"] == nil)
    #expect(defaults.persistentDomain(forName: old)?.count == 2)
}

/// Empties a test's settings. Their file stays, so each test always uses the same name.
func forget(_ name: String) { UserDefaults.standard.removePersistentDomain(forName: name) }
