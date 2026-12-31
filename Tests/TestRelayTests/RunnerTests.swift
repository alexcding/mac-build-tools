import SwiftUI
import Testing
@testable import testrelay

@Test func runnerAddressValidation() {
    let pin = String(repeating: "b", count: 64)
    let record = ["host": "Test.local", "port": "42341", "pin": pin]
    #expect(RunnerDiscovery.Address(record)?.port == 42341)
    for (key, value) in [("host", "external.example"), ("host", "bad\n.local"),
                         ("port", "99999"), ("port", "-1"), ("pin", "abcd")] {
        var bad = record
        bad[key] = value
        #expect(RunnerDiscovery.Address(bad) == nil)
    }
}

@Test @MainActor func runnerPanelStartsPrivate() throws {
    let _ = NSApplication.shared
    let runner = NetworkRunner()
    #expect(!runner.active && runner.invitation.isEmpty && runner.address.isEmpty)
    let view = NSHostingView(rootView: RunnerPanel(runner: runner).background(Color(nsColor: .windowBackgroundColor)))
    view.frame = CGRect(x: 0, y: 0, width: 650, height: 620)
    view.layoutSubtreeIfNeeded()
    #expect(!view.hasAmbiguousLayout)
    #expect(view.fittingSize.height <= 620)
    if let file = ProcessInfo.processInfo.environment["TESTRELAY_RUNNER_PREVIEW"] {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["TESTRELAY_TEST_BONJOUR"] == "1"))
@MainActor func runnerLocalBonjour() async throws {
    let service = RunnerAdvertisement()
    let pin = String(repeating: "a", count: 64)
    // kDNSServiceInterfaceIndexLocalOnly. No socket is opened or advertised on the LAN.
    try service.start(host: "fixture.local", port: 19991, pin: pin, interface: .max)
    defer { service.stop() }
    let discovered = try await Task.detached { try RunnerDiscovery.browse(interface: .max) }.value
    let records = try JSONDecoder().decode([RunnerDiscovery.Address].self, from: Data(discovered.utf8))
    #expect(records.contains { $0.pin == pin && $0.port == 19991 && $0.host == "fixture.local" })
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["TESTRELAY_TEST_BONJOUR"] == "1"))
@MainActor func runnerControlPipe() async throws {
    let host = NetworkRunner()
    let control = """
    import json, sys
    def reply(**extra):
        print(json.dumps(dict(pin='b'*64, port=19992, clients=[], **extra)), flush=True)
    reply()
    for line in sys.stdin:
        request = json.loads(line)
        if request['action'] == 'invite':
            reply(invitation='only-a-fixture')
        elif request['action'] == 'share' and request['id'] == 'mac,tart':
            reply(engines=['mac'], problem='No template')
        elif request['action'] == 'share':
            reply(engines=[request['id']])
        else:
            reply(expired=True)
    """
    host.launch(host: "host.local", args: ["-IBu", "-c", control], interface: .max)
    defer { host.stop() }
    for _ in 0..<80 where host.address.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    try #require(host.address == "host.local:19992", "\(host.problem)")
    host.send("invite")
    for _ in 0..<80 where host.invitation.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    #expect(host.invitation == "only-a-fixture")
    host.send("close")
    for _ in 0..<80 where !host.invitation.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    #expect(host.invitation.isEmpty)
    host.start(environment: .mac)
    for _ in 0..<80 where host.confirmed.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    #expect(host.sharing == [.mac] && host.confirmed == [.mac])
    // The service refuses the VM. This Mac stays on and the reason is shown.
    host.start(environment: .tart)
    #expect(host.sharing == [.mac, .tart])
    for _ in 0..<80 where host.problem.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    #expect(host.sharing == [.mac] && host.problem == "No template")
    host.turnOff(.tart)
    #expect(host.active && !host.stopping)
    host.problem = ""
    host.turnOff(.mac)
    #expect(host.stopping && host.sharing.isEmpty)
    for _ in 0..<80 where host.active { try await Task.sleep(for: .milliseconds(50)) }
    #expect(host.address.isEmpty && !host.active && host.problem.isEmpty)
}

@Test @MainActor func acceptWorkStaysOnUntilThePersonTurnsItOff() async throws {
    let name = "testrelay-tests-accept"
    forget(name)
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { forget(name) }
    func saved() -> [String] { defaults.stringArray(forKey: "acceptsWork") ?? [] }
    #expect(NetworkRunner(defaults: defaults).wanted.isEmpty)
    defaults.set(["mac", "gone"], forKey: "acceptsWork")
    let host = NetworkRunner(defaults: defaults)
    #expect(host.wanted == [.mac])
    // The service fails at first, as before the network is up, and is tried again.
    var starts = 0
    host.begin = { _ in
        starts += 1
        host.launch(host: "host.local", args: ["-IBc", starts == 1 ? "raise SystemExit('No network')" : "import sys; sys.stdin.read()"], interface: .max)
    }
    host.resume()
    for _ in 0..<60 where host.active { try await Task.sleep(for: .milliseconds(50)) }
    #expect(host.problem == "No network\n" && saved() == ["mac", "gone"])
    for _ in 0..<160 where starts < 2 { try await Task.sleep(for: .milliseconds(50)) }
    #expect(starts == 2 && host.active)
    // Quitting is not turning it off.
    host.stop()
    for _ in 0..<60 where host.active { try await Task.sleep(for: .milliseconds(50)) }
    #expect(host.wanted == [.mac] && NetworkRunner(defaults: defaults).wanted == [.mac])
    host.turnOff()
    #expect(NetworkRunner(defaults: defaults).wanted.isEmpty)
    host.resume()
    #expect(starts == 2 && !host.active)
}

@Test @MainActor func hookChangesAreShown() async throws {
    let _ = NSApplication.shared
    let data = try await Task.detached { try RunnerDiscovery.output(["agents", "--show"]) }.value
    let text = String(decoding: data, as: UTF8.self)
    #expect(!text.isEmpty)
    let view = NSHostingView(rootView: HookSheet(changes: .init(text: text)).background(Color.page))
    view.frame = CGRect(origin: .zero, size: view.fittingSize)
    view.layoutSubtreeIfNeeded()
    #expect(view.fittingSize == CGSize(width: 640, height: 520))
    if let folder = ProcessInfo.processInfo.environment["TESTRELAY_PAGES"] {
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/hook.png"))
    }
}

@Test @MainActor func anUpdatedAppComesBackQuietlyOnce() throws {
    let name = "testrelay-tests-updated"
    forget(name)
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { forget(name) }
    defaults.set(true, forKey: "updatedItself")
    #expect(AppUpdater.cameBack(defaults) && !AppUpdater.cameBack(defaults))
}

@Test func runnerLocationsSaveAndResetWithoutTouchingSelectedFolder() throws {
    try Workspace.withTemporaryRoot { tmp in
        let file = tmp.root.appendingPathComponent("Network/locations.json")
        let folder = tmp.root.appendingPathComponent("Existing build folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let existing = folder.appendingPathComponent("keep")
        try Data([1]).write(to: existing)
        let selected = ["sessions": folder.path, "derived": folder.path, "results": folder.path]
        #expect(try RunnerLocations.read(from: file).isEmpty)
        try RunnerLocations.save(selected, replacing: [:], to: file)
        #expect(try RunnerLocations.read(from: file) == selected)
        #expect(throws: Failure.self) { try RunnerLocations.save([:], replacing: [:], to: file) }
        #expect(throws: Failure.self) { try RunnerLocations.save(["xcode": folder.path], replacing: selected, to: file) }
        #expect(throws: Failure.self) { try RunnerLocations.save(["derived": existing.path], replacing: selected, to: file) }
        let removed = ["derived": RunnerLocations.removed, "archives": RunnerLocations.removed]
        try RunnerLocations.save(removed, replacing: selected, to: file)
        #expect(try RunnerLocations.read(from: file) == removed)
        try RunnerLocations.save([:], replacing: removed, to: file)
        #expect(try RunnerLocations.read(from: file).isEmpty)
        #expect(try Data(contentsOf: existing) == Data([1]))
    }
}

@Test @MainActor func runnerLocationsLayout() throws {
    let _ = NSApplication.shared
    try Workspace.withTemporaryRoot { tmp in
        let file = tmp.root.appendingPathComponent("settings.json")
        let view = NSHostingView(rootView: DisposablePanel(copying: .constant(false), file: file).background(Color(nsColor: .windowBackgroundColor)))
        view.frame = CGRect(x: 0, y: 0, width: 648, height: 454)
        view.layoutSubtreeIfNeeded()
        #expect(!view.hasAmbiguousLayout)
        #expect(view.fittingSize.height <= view.frame.height)
        if let path = ProcessInfo.processInfo.environment["TESTRELAY_RUNNER_PREVIEW"] {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".locations.png"))
        }
    }
}
