// Compiled and invoked inside a running Mac guest by vm_agent.py.
// Uses only the guest's primary display, native event stream and clipboard.
import AppKit
import ScreenCaptureKit

struct DesktopError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct Request: Decodable {
    let action: String
    let x, y, endX, endY, delta: Int?
    let button, key, text, mode: String?

    func point(_ x: Int?, _ y: Int?) throws -> CGPoint {
        guard let x, let y, x >= 0, y >= 0, x < 1440, y < 900 else {
            throw DesktopError("Use a point inside the 1440 × 900 guest display.")
        }
        return CGPoint(x: x, y: y)
    }
}

@main
struct GuestDesktop {
    static func checkGuest() throws {
        var virtual: Int32 = 0
        var size = MemoryLayout.size(ofValue: virtual)
        guard geteuid() != 0, ProcessInfo.processInfo.environment["TESTRELAY_VM"] == "1",
              sysctlbyname("kern.hv_vmm_present", &virtual, &size, nil, 0) == 0, virtual == 1 else {
            throw DesktopError("This helper requires a disposable guest.")
        }
    }

    @MainActor static func capture() async throws -> Data {
        guard CGPreflightScreenCaptureAccess() else {
            throw DesktopError("Screen capture is unavailable in this guest.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            throw DesktopError("No guest display.")
        }
        let config = SCStreamConfiguration()
        config.width = 1440
        config.height = 900
        config.showsCursor = true
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.88]) else {
            throw DesktopError("Cannot encode the Mac desktop.")
        }
        return data
    }

    static func mouse(_ kind: CGEventType, at location: CGPoint, button: CGMouseButton = .left,
                      count: Int64 = 1) throws {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: location, mouseButton: button) else {
            throw DesktopError("Cannot create a mouse event.")
        }
        event.setIntegerValueField(.mouseEventClickState, value: count)
        event.post(tap: .cghidEventTap)
        usleep(14_000)
    }

    static let keys: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
        "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
        "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49,
        "`": 50, "delete": 51, "backspace": 51, "escape": 53, "home": 115, "end": 119,
        "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126
    ]

    static func press(_ chord: String) throws {
        let parts = chord.lowercased().components(separatedBy: "+")
        guard let key = parts.last, let code = keys[key] else { throw DesktopError("Unknown Mac key.") }
        var flags = CGEventFlags()
        for part in parts.dropLast() {
            switch part {
            case "command", "cmd": flags.insert(.maskCommand)
            case "control", "ctrl": flags.insert(.maskControl)
            case "shift": flags.insert(.maskShift)
            case "option", "alt": flags.insert(.maskAlternate)
            default: throw DesktopError("Unknown Mac modifier.")
            }
        }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
                throw DesktopError("Cannot create a keyboard event.")
            }
            event.flags = flags
            event.post(tap: .cghidEventTap)
            usleep(18_000)
        }
    }

    // A native text field can accept key events in a small app with no
    // Edit menu. Relying on Cmd+V there silently leaves the field unchanged.
    static func typeText(_ text: String) throws {
        guard text.unicodeScalars.count <= 1024 else { throw DesktopError("Use paste for long text.") }
        for character in text {
            let units = Array(String(character).utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else {
                    throw DesktopError("Cannot create a guest keyboard event.")
                }
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.post(tap: .cghidEventTap)
            }
            usleep(4_000)
        }
    }

    @MainActor static func input(_ request: Request) throws {
        guard CGPreflightPostEventAccess() else {
            throw DesktopError("Input access is unavailable in this guest.")
        }
        switch request.action {
        case "desktop_key":
            try press(request.key ?? "")
        case "desktop_type":
            guard let text = request.text, !text.isEmpty else { throw DesktopError("Empty text.") }
            if request.mode != "paste" { return try typeText(text) }
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            guard clipboard.setString(text, forType: .string) else { throw DesktopError("Cannot paste in the guest.") }
            try press("cmd+v")
        case "desktop_click":
            let p = try request.point(request.x, request.y)
            let right = request.button == "right"
            try mouse(.mouseMoved, at: p)
            for click in 1...(request.button == "double" ? 2 : 1) {
                try mouse(right ? .rightMouseDown : .leftMouseDown, at: p, button: right ? .right : .left, count: Int64(click))
                try mouse(right ? .rightMouseUp : .leftMouseUp, at: p, button: right ? .right : .left, count: Int64(click))
            }
        case "desktop_drag":
            let start = try request.point(request.x, request.y), end = try request.point(request.endX, request.endY)
            try mouse(.mouseMoved, at: start)
            try mouse(.leftMouseDown, at: start)
            defer { try? mouse(.leftMouseUp, at: end) }
            for step in 1...20 {
                let t = CGFloat(step) / 20
                try mouse(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            }
        case "desktop_scroll":
            let p = try request.point(request.x, request.y)
            guard let delta = request.delta, (-5000...5000).contains(delta),
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta), wheel2: 0, wheel3: 0) else {
                throw DesktopError("Invalid scroll distance.")
            }
            try mouse(.mouseMoved, at: p)
            event.location = p
            event.post(tap: .cghidEventTap)
        default:
            throw DesktopError("Unknown guest desktop action.")
        }
    }

    @MainActor static func main() async {
        do {
            try checkGuest()
            guard CGDisplayBounds(CGMainDisplayID()) == CGRect(x: 0, y: 0, width: 1440, height: 900) else {
                throw DesktopError("The guest display size changed. Start a new desktop.")
            }
            let request = try JSONDecoder().decode(Request.self, from: FileHandle.standardInput.readDataToEndOfFile())
            if request.action == "desktop_screenshot" {
                let data = try await capture()
                try FileHandle.standardOutput.write(contentsOf: data)
            } else {
                try input(request)
                print("OK")
            }
        } catch {
            print((error as? DesktopError)?.message ?? "The guest desktop action failed.")
            exit(1)
        }
    }
}
