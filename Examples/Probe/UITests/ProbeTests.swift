import CoreGraphics
import Darwin
import XCTest
#if os(macOS) && MBT_BACKGROUND_PROBE
import AppKit
#endif

final class ProbeTests: XCTestCase {
    #if os(macOS) && MBT_BACKGROUND_PROBE
    // Observe the exact app launched by Mac Build Tools. Never use launch(),
    // activate(), click() or typeText() in the host login.
    @MainActor
    func testObserveBackgroundResult() throws {
        continueAfterFailure = false
        let id = "com.alexcding.macbuildtools.probe"
        let pid = try XCTUnwrap(ProcessInfo.processInfo.environment["MBT_OBSERVE_PID"].flatMap(Int32.init))
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        XCTAssertEqual(running.map(\.processIdentifier), [pid])
        let process = try XCTUnwrap(running.first)
        XCTAssertFalse(process.isActive)
        let app = XCUIApplication(url: try XCTUnwrap(process.bundleURL))
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 2))
        XCTAssertTrue(app.windows["Mac Build Tools Desktop Probe"].exists)
        XCTAssertEqual(app.textFields["phrase"].value as? String, "Mac Build Tools background")
        XCTAssertTrue(app.buttons["confirm"].exists)
        XCTAssertTrue(app.staticTexts["Mac Build Tools background"].exists)
        XCTAssertFalse(process.isActive)
    }
    #endif

    private func requireIsolatedDesktop() throws {
        #if os(macOS) && MBT_VM_PROBE
        // A headless Mac VM has its own active console. Never accept the host
        // console just because the caller passed a flag or environment value.
        var virtualized: Int32 = 0
        var size = MemoryLayout.size(ofValue: virtualized)
        guard sysctlbyname("kern.hv_vmm_present", &virtualized, &size, nil, 0) == 0,
              size == MemoryLayout<Int32>.size, virtualized == 1 else {
            throw NSError(domain: "Mac Build Tools", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "This probe requires a virtual Mac."])
        }
        #elseif os(macOS)
        let state = try XCTUnwrap(CGSessionCopyCurrentDictionary() as? [String: Any])
        guard state["kCGSSessionOnConsoleKey"] as? Bool == false else {
            throw NSError(domain: "Mac Build Tools", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Refusing input on the active desktop."])
        }
        #endif
    }

    @MainActor
    private func select(_ element: XCUIElement) throws {
        try requireIsolatedDesktop()
        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
    }

    @MainActor
    func testBackgroundInput() throws {
        continueAfterFailure = false
        try requireIsolatedDesktop()
        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }
        let field = app.textFields["phrase"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        try select(field)
        try requireIsolatedDesktop()
        field.typeText("macbuildtools")
        try select(app.buttons["confirm"])
        XCTAssertTrue(app.staticTexts["macbuildtools"].waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
