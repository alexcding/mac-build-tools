import AppKit
import CoreVideo
import SwiftUI
import Testing
@testable import testrelay

@Test @MainActor func desktopToolsStayInOneView() throws {
    _ = NSApplication.shared
    let before = Set(NSScreen.screens.map(\.displayID))
    let session = try DesktopWorkspace(display: nil, hasViewer: true)
    defer { session.finish() }
    #expect(session.environment["TESTRELAY_DISPLAY_ID"] == nil)
    #expect(session.activity.childPID == nil)
    let canvas = NSHostingView(rootView: DesktopCanvas(desktop: session))
    canvas.frame = CGRect(x: 0, y: 0, width: 960, height: 620)
    canvas.layoutSubtreeIfNeeded()
    #expect(canvas.window == nil)
    #expect(before == Set(NSScreen.screens.map(\.displayID)))
    let home = session.workspace.root.appendingPathComponent("home")
    session.browse(home)
    #expect(try session.shell("pwd", in: session.directory).currentDirectoryURL?.path == home.path)
    session.finish()
    #expect(!FileManager.default.fileExists(atPath: home.path))
}

@Test func internalWindowsRestoreAndStayInsideTheViewer() {
    var layout = DesktopLayout()
    let space = CGSize(width: 720, height: 460)
    let box = CGRect(origin: .zero, size: space)
    for tool in DesktopTool.allCases {
        layout.show(tool)
        #expect(layout.front == tool)
        #expect(box.contains(layout.frame(tool, in: space)))
        for origin in [CGPoint(x: -700, y: -100), CGPoint(x: 1600, y: 900)] {
            layout.setFrame(CGRect(origin: origin, size: tool.minimum), for: tool, in: space)
            #expect(box.contains(layout.frame(tool, in: space)))
        }
        let prior = layout.frame(tool, in: space)
        layout.zoom(tool)
        #expect(layout.frame(tool, in: space) == box)
        layout.minimize(tool)
        #expect(layout.front != tool)
        layout.show(tool)
        layout.zoom(tool)
        #expect(layout.frame(tool, in: space) == prior)
        #expect(layout.order.filter { $0 == tool }.count == 1)
        layout.close(tool)
        #expect(!layout.order.contains(tool))
    }
}

@Test @MainActor func folderRenameAndTrashNeverFollowLinksOrOverwrite() throws {
    let desktop = try DesktopWorkspace(display: nil, hasViewer: false)
    let external = try Workspace()
    defer { desktop.finish(); try? external.remove() }
    let root = desktop.workspace.root
    let project = desktop.workspace.project
    let trash = root.appendingPathComponent("home/.Trash")
    let fm = FileManager.default
    for name in ["", ".", "..", "../escape", "a/b"] {
        #expect(throws: Failure.self) { try SessionFiles.newFolder(name, in: project, root: root) }
    }
    try SessionFiles.newFolder("Test", in: project, root: root)
    let first = try #require(SessionFiles.list(project, root: root).first)
    try SessionFiles.move(first, to: project, name: "Files", root: root)
    let renamed = try #require(SessionFiles.list(project, root: root).first)
    #expect(renamed.name == "Files")
    let link = project.appendingPathComponent("link")
    try fm.createSymbolicLink(at: link, withDestinationURL: external.root)
    #expect(throws: Failure.self) { try SessionFiles.newFolder("escape", in: link, root: root) }
    #expect(throws: Failure.self) { try SessionFiles.move(renamed, to: link, name: "escape", root: root) }
    #expect(!fm.fileExists(atPath: external.root.appendingPathComponent("escape").path))
    try SessionFiles.move(renamed, to: trash, name: "Files", root: root)
    let moved = try #require(SessionFiles.list(trash, root: root).first)
    try SessionFiles.newFolder("Files", in: project, root: root)
    #expect(throws: Failure.self) { try SessionFiles.move(moved, to: project, name: "Files", root: root) }
    try SessionFiles.move(moved, to: project, name: "Restored", root: root)
    #expect(try SessionFiles.list(trash, root: root).isEmpty)
}

@Test @MainActor func browserUsesEphemeralStorageAndRestrictsNavigation() {
    #expect(BrowserSession.allowed(URL(string: "http://127.0.0.1:4000")))
    #expect(BrowserSession.allowed(URL(string: "https://example.com")))
    for value in ["file:///Users/", "mailto:test@example.com", "x-apple.systempreferences:com.apple.preference.security"] {
        #expect(!BrowserSession.allowed(URL(string: value)))
    }
    #expect(!BrowserSession().web.configuration.websiteDataStore.isPersistent)
}

@Test func streamKeepsNewestFrameWithOnlyOneCallback() {
    let queue = LatestFrame<Int>()
    #expect(queue.put(0))
    for index in 1...1000 { #expect(!queue.put(index)) }
    #expect(queue.take() == 1000)
    #expect(queue.take() == nil)
    #expect(queue.put(1001))
    #expect(queue.take() == 1001)
    #expect(DesktopFrames.interval.timescale == 60)
}

@Test @MainActor func videoLayerHoldsAndReleasesTheCapturedSurface() throws {
    var pixels: CVPixelBuffer?
    let settings = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
    let result = CVPixelBufferCreate(nil, 320, 200, kCVPixelFormatType_32BGRA, settings, &pixels)
    try #require(result == kCVReturnSuccess)
    let buffer = try #require(pixels)
    let video = DisplayRenderer()
    let layer = CALayer()
    video.layer = layer
    video.frame = DisplayFrame(buffer)
    #expect(video.frame?.width == 320)
    #expect(video.frame?.height == 200)
    #expect(layer.contents != nil)
    #expect(video.frame?.thumbnail()?.isEmpty == false)
    video.frame = nil
    #expect(layer.contents == nil)
}

@Test @MainActor func automationFramesOnlyComeFromThisSession() throws {
    let session = try DesktopWorkspace(display: nil, hasViewer: true)
    defer { session.finish() }
    let path = try #require(session.environment["TESTRELAY_FRAME"])
    let frame = URL(fileURLWithPath: path)
    #expect(frame.deletingLastPathComponent().path == session.workspace.root.path)
    let other = try Workspace()
    defer { try? other.remove() }
    let panel = DemoPanel(frame: NSRect(x: 0, y: 0, width: 430, height: 250))
    let rep = try #require(panel.bitmapImageRepForCachingDisplay(in: panel.bounds))
    panel.cacheDisplay(in: panel.bounds, to: rep)
    let data = try #require(rep.representation(using: .png, properties: [:]))
    let outside = other.root.appendingPathComponent("other.png")
    try data.write(to: outside)
    try FileManager.default.createSymbolicLink(at: frame, withDestinationURL: outside)
    session.automation.refresh()
    #expect(session.automation.image == nil)
    try FileManager.default.removeItem(at: frame)
    try data.write(to: frame, options: .atomic)
    session.automation.refresh()
    #expect(session.automation.count == 1)
    #expect(session.automation.image != nil)
    session.automation.refresh()
    #expect(session.automation.count == 1)
    try data.write(to: frame, options: .atomic)
    session.automation.refresh()
    #expect(session.automation.count == 2)
    session.finish()
    #expect(session.automation.image == nil)
}

@Test @MainActor func unitTestViewerRequiresARealPassingCase() throws {
    #expect(!Console.confirmedTest("Executed 0 tests, with 0 failures"))
    #expect(!Console.confirmedTest("Executed 1 test, with 0 failures"))
    #expect(!Console.confirmedTest("Test Case '-[ProbeFormTests.ProbeFormTests testConfirmation]' failed"))
    #expect(Console.confirmedTest("""
        Test Case '-[ProbeFormTests.ProbeFormTests testConfirmation]' passed (2 seconds).
        Executed 1 test, with 0 failures (0 unexpected)
        """))
    let desktop = try DesktopWorkspace(display: nil, hasViewer: false)
    defer { desktop.finish() }
    desktop.runUnitTest(plugins: nil)
    #expect(!desktop.console.running)
    #expect(desktop.console.passed == false)
    #expect(desktop.console.text.contains("packaged"))
    let closed = try DesktopWorkspace(display: nil, hasViewer: false)
    closed.finish()
    closed.runUnitTest()
    #expect(!closed.console.running)
    #expect(!closed.console.unitTest)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["TESTRELAY_TEST_PLUGINS"] != nil))
@MainActor func packagedUnitTestStreamsAndCanRunAgain() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let path = env["TESTRELAY_TEST_PLUGINS"] else { return }
    _ = NSApplication.shared
    let desktop = try DesktopWorkspace(display: nil, hasViewer: true)
    defer { desktop.finish() }
    let screens = Set(NSScreen.screens.map(\.displayID))
    let plugins = URL(fileURLWithPath: path)
    desktop.runUnitTest(plugins: plugins)
    let canvas = NSHostingView(rootView: DesktopCanvas(desktop: desktop))
    canvas.frame = CGRect(x: 0, y: 0, width: 1060, height: 610)
    canvas.layoutSubtreeIfNeeded()
    for round in 1...2 {
        if round == 2 { desktop.runUnitTest(plugins: plugins) }
        try #require(desktop.console.running, "\(desktop.console.text)")
        let pid = desktop.console.pid
        desktop.runUnitTest(plugins: plugins)
        #expect(desktop.console.pid == pid)
        #expect(desktop.automation.count == 0)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        var live = false
        while desktop.console.running && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
            if desktop.automation.count > 2 && desktop.console.running { live = true }
        }
        try #require(desktop.console.passed == true, "\(desktop.console.text)")
        #expect(live)
        #expect(desktop.automation.count > 3)
        #expect(desktop.automation.image != nil)
        #expect(desktop.console.status == "1 test passed")
        #expect(screens == Set(NSScreen.screens.map(\.displayID)))
        #expect(canvas.window == nil)
        if round == 1, let output = env["TESTRELAY_TEST_PREVIEW"] {
            try await Task.sleep(for: .milliseconds(100))
            canvas.layoutSubtreeIfNeeded()
            let bitmap = try #require(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
            canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output))
        }
    }
}

@Test @MainActor func resolutionScalesOnlyTheCanvasAndLeavesTheDesktopIntact() throws {
    let model = VirtualDesktop()
    let area = CGSize(width: 931, height: 598)
    let originalScreens = Set(NSScreen.screens.map(\.displayID))
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: area), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.configureViewer()
    #expect(window.styleMask.contains(.resizable))
    #expect(window.collectionBehavior.contains(.fullScreenPrimary))
    #expect(!window.collectionBehavior.contains(.fullScreenAuxiliary))
    #expect(!window.collectionBehavior.contains(.fullScreenNone))
    for resolution in ViewerResolution.allCases {
        model.resolution = resolution
        let fit = resolution.layout(in: area)
        #expect(fit.size == resolution.size ?? area)
        #expect(fit.scale > 0)
        #expect(fit.size.width * fit.scale <= area.width + 0.01)
        #expect(fit.size.height * fit.scale <= area.height + 0.01)
        let layout = DesktopLayout(initial: .automation)
        #expect(layout.front == .automation)
        #expect(CGRect(origin: .zero, size: fit.size).contains(layout.frame(.automation, in: fit.size)))
    }
    model.windowDidEnterFullScreen(Notification(name: NSWindow.didEnterFullScreenNotification))
    #expect(model.isFullScreen)
    model.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification))
    #expect(!model.isFullScreen)
    #expect(Set(NSScreen.screens.map(\.displayID)) == originalScreens)
}
