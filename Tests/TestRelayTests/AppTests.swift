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
