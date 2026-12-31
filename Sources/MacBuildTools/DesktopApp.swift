import AppKit
import ApplicationServices

// The live probe is a separate process with an actual WindowServer window.
// It never orders a window onto a fallback screen or becomes the key app.
@MainActor
func runDisplayProbe(_ id: CGDirectDisplayID) throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let screen = NSScreen.screens.first(where: { $0.displayID == id }),
          id != CGMainDisplayID(), CGDisplayIsInMirrorSet(id) == 0 else {
        throw Failure("Virtual display unavailable.")
    }
    let panel = DemoPanel(frame: NSRect(x: 0, y: 0, width: 430, height: 250), title: "Virtual desktop input")
    let window = NSPanel(contentRect: panel.bounds, styleMask: [.titled, .nonactivatingPanel],
                         backing: .buffered, defer: false, screen: screen)
    window.title = "Mac Build Tools Test App"
    window.hidesOnDeactivate = false
    window.isReleasedWhenClosed = false
    panel.button.keyEquivalent = "\r"
    window.contentView = panel
    window.setFrame(DisplayTarget.frame(for: window.frame, in: screen.visibleFrame), display: false)
    window.orderFrontRegardless()
    let parent = getppid()
    _ = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
        if getppid() != parent || CGDisplayIsOnline(id) == 0 { exit(0) }
    }
    withExtendedLifetime(window) { app.run() }
}

/// Only the direct child is eligible for placement or input. No system-wide
/// hit testing, activation, global event posting or cursor movement.
@MainActor
final class DesktopApp {
    let process = Process()
    private(set) var bounds: CGRect
    let isProbe: Bool
    private var field: AXUIElement?
    private var fieldPoint: CGPoint?
    private var stopped = false
    private var app: AXUIElement { AXUIElementCreateApplication(process.processIdentifier) }

    init(display: CGDirectDisplayID, bundle: URL?, desktop: DesktopWorkspace) throws {
        guard AXIsProcessTrusted() else { throw Failure("Allow Accessibility for Mac Build Tools to control test windows.") }
        bounds = CGDisplayBounds(display)
        isProbe = bundle == nil
        let executable: URL
        if let bundle {
            guard bundle.pathExtension == "app", let binary = Bundle(url: bundle)?.executableURL,
                  FileManager.default.isExecutableFile(atPath: binary.path) else { throw Failure("Select a native Mac app.") }
            if let identifier = Bundle(url: bundle)?.bundleIdentifier,
               !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty {
                throw Failure("That app is running. Choose a separate test build to avoid disturbing its windows.")
            }
            executable = binary
        } else { executable = toolURL }
        let args = isProbe ? [executable.path, "_display-probe", String(display)] : [executable.path]
        try desktop.prepare(process, in: desktop.workspace.project, args: args)
        process.environment?["NSQuitAlwaysKeepsWindows"] = "0"
        try process.run()
    }

    func finish() {
        guard !stopped else { return }
        stopped = true
        terminateGroup(process)
    }

    // macOS can reposition our monitor when another display connects.
    // A drag or an editor anchored to old global coordinates is no longer valid.
    func relocate(to bounds: CGRect) {
        self.bounds = bounds
        field = nil
        fieldPoint = nil
        endDrag()
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func owns(_ element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        return !stopped && process.isRunning && AXUIElementGetPid(element, &pid) == .success && pid == process.processIdentifier
    }

    private func rect(_ element: AXUIElement) -> CGRect? {
        guard let pos = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute),
              CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    struct WindowPlacementFailure: Error, CustomStringConvertible {
        let description = "A test window could not be placed on the virtual display."
    }

    /// AX coordinates and CGDisplayBounds both have a top-left origin.
    func placeWindows() throws -> CGRect? {
        guard process.isRunning else { throw Failure("Test app exited. No other app was attached.") }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != process.processIdentifier else {
            throw Failure("The test app took focus and was stopped.")
        }
        let target = app
        AXUIElementSetMessagingTimeout(target, 0.35)
        let windows = attribute(target, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var first: CGRect?
        for window in windows where owns(window) {
            guard let box = rect(window), !box.isEmpty else { continue }
            if !bounds.contains(box) {
                let area = bounds.insetBy(dx: 28, dy: 48)
                let frame = DisplayTarget.frame(for: box, in: area)
                var size = frame.size, point = frame.origin
                if frame.size != box.size, let value = AXValueCreate(.cgSize, &size) {
                    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
                }
                if let value = AXValueCreate(.cgPoint, &point) {
                    AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
                }
            }
            guard let placed = rect(window), bounds.contains(placed) else {
                throw WindowPlacementFailure()
            }
            if first == nil { first = placed }
        }
        return first
    }

    private func hit(_ point: CGPoint) throws -> AXUIElement {
        var element: AXUIElement?
        guard process.isRunning, bounds.contains(point),
              AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success,
              let element, owns(element), let box = rect(element), box.contains(point), bounds.contains(box) else {
            throw Failure("No control belonging to the test app at that point.")
        }
        return element
    }

    func click(_ point: CGPoint) throws -> String {
        field = nil
        fieldPoint = nil
        let element = try hit(point)
        let role = attribute(element, kAXRoleAttribute) as? String ?? ""
        if [kAXTextFieldRole, kAXTextAreaRole].contains(role),
           attribute(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole {
            field = element
            fieldPoint = point
            return "Type directly in the field. Press Escape to release input."
        }
        guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
            throw Failure("This control does not support a background press.")
        }
        return "Sent a background press."
    }

    func setText(_ text: String) throws {
        guard let field, let fieldPoint, CFEqual(try hit(fieldPoint), field),
              AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success,
              attribute(field, kAXValueAttribute) as? String == text else {
            throw Failure("Select an editable plain text field on the virtual display.")
        }
    }


    func point(_ normalized: CGPoint) -> CGPoint {
        CGPoint(x: bounds.minX + normalized.x * bounds.width, y: bounds.minY + normalized.y * bounds.height)
    }

    struct Editor {
        let frame: CGRect
        let value: String
        let multiline: Bool
    }

    func editor() throws -> Editor? {
        guard let field, let fieldPoint else { return nil }
        guard CFEqual(try hit(fieldPoint), field), let frame = rect(field),
              attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              let text = attribute(field, kAXValueAttribute) as? String else {
            throw Failure("Field is no longer available.")
        }
        return Editor(frame: frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY),
                      value: text, multiline: attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole)
    }

    func pressDefault() throws {
        guard let field, let fieldPoint, CFEqual(try hit(fieldPoint), field),
              let window = related(field, kAXWindowAttribute) else {
            throw Failure("Field is no longer available.")
        }
        if let button = related(window, kAXDefaultButtonAttribute), let box = rect(button),
           bounds.contains(box), AXUIElementPerformAction(button, kAXPressAction as CFString) == .success { return }
        if isProbe, let box = rect(window) {
            _ = try click(CGPoint(x: box.minX + 340, y: box.maxY - 130))
            return
        }
        throw Failure("Value saved. Click the button to submit.")
    }

    private func related(_ item: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(item, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        return owns(element) ? element : nil
    }

    func contextMenu(_ point: CGPoint) throws {
        let target = try hit(point)
        guard AXUIElementPerformAction(target, kAXShowMenuAction as CFString) == .success else {
            throw Failure("No background menu available here.")
        }
    }

    private var dragTarget: (AXUIElement, CGRect, CGPoint)?

    func startDrag(_ point: CGPoint) throws {
        dragTarget = nil
        let target = try hit(point)
        let role = attribute(target, kAXRoleAttribute) as? String
        if role == kAXSliderRole, let box = rect(target) {
            dragTarget = (target, box, point)
            return
        }
        let window = role == kAXWindowRole ? target : related(target, kAXWindowAttribute)
        guard let window, let box = rect(window), point.y - box.minY < 28,
              ![kAXButtonRole, kAXTextFieldRole].contains(role ?? "") else {
            throw Failure("Drag a title bar or a slider.")
        }
        dragTarget = (window, box, point)
    }

    func endDrag() { dragTarget = nil }

    func drag(to point: CGPoint) throws {
        guard let (element, box, start) = dragTarget, owns(element), let current = rect(element),
              bounds.contains(current), bounds.contains(point) else { throw Failure("Drag ended.") }
        if attribute(element, kAXRoleAttribute) as? String == kAXSliderRole {
            let minValue = (attribute(element, kAXMinValueAttribute) as? NSNumber)?.doubleValue ?? 0
            let maxValue = (attribute(element, kAXMaxValueAttribute) as? NSNumber)?.doubleValue ?? 1
            let ratio = box.width >= box.height ? (point.x - box.minX) / box.width : (box.maxY - point.y) / box.height
            let value = minValue + (maxValue - minValue) * max(0, min(1, ratio))
            guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, NSNumber(value: value)) == .success else {
                throw Failure("This slider does not allow background changes.")
            }
        } else {
            var origin = Self.dragOrigin(box: box, from: start, to: point, bounds: bounds)
            guard let value = AXValueCreate(.cgPoint, &origin),
                  AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success else {
                throw Failure("Window does not support dragging.")
            }
        }
    }

    nonisolated static func dragOrigin(box: CGRect, from start: CGPoint, to point: CGPoint, bounds: CGRect) -> CGPoint {
        CGPoint(x: max(bounds.minX, min(bounds.maxX - box.width, box.minX + point.x - start.x)),
                y: max(bounds.minY, min(bounds.maxY - box.height, box.minY + point.y - start.y)))
    }

    func scroll(at point: CGPoint, dx: CGFloat, dy: CGFloat) throws {
        var item: AXUIElement? = try hit(point)
        let vertical = abs(dy) >= abs(dx)
        let key = vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute
        for _ in 0..<16 {
            guard let target = item else { break }
            if let bar = related(target, key), let old = attribute(bar, kAXValueAttribute) as? NSNumber {
                let delta = (vertical ? dy : dx) / 1200
                let value = max(0, min(1, old.doubleValue - delta))
                if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: value)) == .success { return }
            }
            item = related(target, kAXParentAttribute)
        }
        // Some scroll views have no accessible bars. Post only to this child.
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(clamping: Int(dy.rounded())),
                                  wheel2: Int32(clamping: Int(dx.rounded())), wheel3: 0),
              process.isRunning else { throw Failure("Cannot scroll this control.") }
        event.location = point
        event.postToPid(process.processIdentifier)
    }

    func sendKey(_ key: UInt16, modifiers: NSEvent.ModifierFlags, characters: String?) throws {
        guard !stopped, process.isRunning,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
            throw Failure("Keyboard unavailable.")
        }
        let flags = modifiers.intersection([.shift, .control, .option, .command, .function])
        for event in [down, up] {
            event.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            if let characters, !characters.isEmpty {
                let units = Array(characters.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.postToPid(process.processIdentifier)
        }
    }

    func value(at point: CGPoint) throws -> String? {
        attribute(try hit(point), kAXValueAttribute) as? String
    }
}

struct DesktopScript: Sendable {
    struct Step: Decodable, Sendable {
        enum Action: String, Decodable { case click, text, expect, wait, run }
        let action: Action
        let x: Double?
        let y: Double?
        let value: String?
        let milliseconds: Int?

        func location(in window: CGRect) throws -> CGPoint {
            guard let x, let y, x >= 0, y >= 0, x < window.width, y < window.height else {
                throw Failure("Point outside the test window.")
            }
            return CGPoint(x: window.minX + x, y: window.minY + y)
        }
    }

    let app: URL?
    let steps: [Step]

    init(app: URL?, data: Data) throws {
        self.app = app
        steps = try JSONDecoder().decode([Step].self, from: data)
        guard !steps.isEmpty, steps.count <= 1000, steps.contains(where: { $0.action == .expect }) else {
            throw Failure("Provide 1–1000 steps with at least one expect action.")
        }
        for step in steps {
            switch step.action {
            case .wait:
                guard let ms = step.milliseconds, (1...30000).contains(ms) else { throw Failure("Invalid wait duration.") }
            case .run:
                guard let command = step.value, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      (1...300000).contains(step.milliseconds ?? 30000) else { throw Failure("Invalid run command or timeout.") }
            case .text:
                guard step.value != nil else { throw Failure("Missing text value.") }
            case .click, .expect:
                guard let x = step.x, let y = step.y, x >= 0, y >= 0,
                      step.action != .expect || step.value != nil else { throw Failure("Missing coordinates or expected value.") }
            }
        }
    }
}
