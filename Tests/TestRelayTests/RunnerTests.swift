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
