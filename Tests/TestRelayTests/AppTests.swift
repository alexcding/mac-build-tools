import SwiftUI
import Testing
@testable import testrelay

@Test @MainActor func dashboardLayout() throws {
    let _ = NSApplication.shared
    let view = NSHostingView(rootView: Dashboard())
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
