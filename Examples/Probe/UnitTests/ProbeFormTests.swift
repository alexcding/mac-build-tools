import AppKit
import XCTest

// A hostless XCTest exercising the same AppKit form as DesktopProbe.app.
// Only the detached view is rendered. No window or system input is needed.
final class ProbeFormTests: XCTestCase {
    @MainActor
    func testConfirmation() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let form = ProbeForm(frame: NSRect(x: 0, y: 0, width: 440, height: 238))
        let view = try OffscreenView(form)
        let phrase = "testrelay"
        let watching = ProcessInfo.processInfo.environment["TESTRELAY_FRAME"] != nil
        func show(_ delay: TimeInterval) throws {
            try view.publish()
            if watching { Thread.sleep(forTimeInterval: delay) }
        }

        XCTAssertNil(form.window)
        XCTAssertEqual(form.result.stringValue, "")
        try show(0.55)
        try view.click(x: 64, y: 97)
        try show(0.4)
        for letter in phrase {
            try view.type(String(letter))
            try show(0.14)
        }
        XCTAssertEqual(form.phrase.stringValue, phrase)
        XCTAssertEqual(form.result.stringValue, "")
        try view.click(x: 43, y: 144)
        try show(0)
        XCTAssertEqual(form.result.stringValue, phrase)
        XCTAssertNil(form.window)
    }
}
