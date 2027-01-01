import AppKit
import SwiftUI

/// One click, key or scroll made on the picture of an app open on another Mac. Places are parts of the picture, 0 to 1.
struct AppInput: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case down, up, drag, move, scroll, keyDown, keyUp, release
        /// Not for the app: a picture was shown, and one that needs none before it is wanted.
        case shown, fresh
        /// A simulator's alone: a full picture of its screen, and its device on its side or upright again.
        case screenshot, turn
        /// One of its buttons, by the name in text.
        case press
        /// A Mac app's alone: how large its windows together should be, x by y in points. key counts them.
        case size
    }
    var kind: Kind
    var x = 0.0, y = 0.0
    var button = 0, clicks = 1
    var dx = 0.0, dy = 0.0
    var key = 0, text = ""
    var flags: UInt = 0
}

extension AppInput {
    /// Only the kind is always told.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ other: T) throws -> T { try values.decodeIfPresent(T.self, forKey: key) ?? other }
        self.init(kind: try values.decode(Kind.self, forKey: .kind), x: try value(.x, 0), y: try value(.y, 0),
                  button: try value(.button, 0), clicks: try value(.clicks, 1), dx: try value(.dx, 0), dy: try value(.dy, 0),
                  key: try value(.key, 0), text: try value(.text, ""), flags: try value(.flags, 0))
    }
}

/// Posts input to the app a run built, and to nothing else. The pointer of the Mac it runs on is never moved.
final class AppInputPoster {
    /// Clicks in another app's window need it.
    static var allowed: Bool { AXIsProcessTrusted() && place != nil }

    // An event posted to one app carries no place in its window. AppKit then takes it for the window's corner.
    private typealias Place = @convention(c) (CGEvent, CGPoint) -> Void
    private static let place = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation").map { unsafeBitCast($0, to: Place.self) }

    struct Window: Equatable { let number: Int, pid: pid_t, frame: CGRect }

    private let folder: String
    private var held: (window: Window, button: Int, at: CGPoint)?
    private var focus: pid_t?
    init(folder: String) { self.folder = folder }

    static func point(_ input: AppInput, in area: CGRect) -> CGPoint? {
        guard input.x.isFinite, input.y.isFinite, (0...1).contains(input.x), (0...1).contains(input.y), !area.isEmpty else { return nil }
        return CGPoint(x: area.minX + input.x * area.width, y: area.minY + input.y * area.height)
    }

    /// The app's own windows, front first.
    private func windows() -> [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, let number = info[kCGWindowNumber as String] as? Int,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
                  info[kCGWindowAlpha as String] as? Double ?? 1 > 0, mine(pid) else { return nil }
            return Window(number: number, pid: pid, frame: frame)
        }
    }

    private func mine(_ pid: pid_t) -> Bool { AppPicture.inside(AppPicture.executable(pid), folder) }

    /// area is where the last picture was, on the display.
    func post(_ input: AppInput, area: CGRect) {
        switch input.kind {
        case .down:
            guard let point = Self.point(input, in: area), let window = windows().first(where: { $0.frame.contains(point) }) else { return }
            release()
            activate(window.pid)
            focus = window.pid
            held = (window, input.button, point)
            mouse(input, point, window)
        case .drag, .up:
            guard let held, held.button == input.button else { return }
            let point = Self.point(input, in: area) ?? held.at
            self.held = input.kind == .up ? nil : (held.window, held.button, point)
            mouse(input, point, held.window)
        case .move:
            guard held == nil, let point = Self.point(input, in: area), let window = windows().first(where: { $0.frame.contains(point) }) else { return }
            mouse(input, point, window)
        case .scroll:
            guard let point = Self.point(input, in: area), let window = windows().first(where: { $0.frame.contains(point) }),
                  abs(input.dx) < 10_000, abs(input.dy) < 10_000,
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(input.dy), wheel2: Int32(input.dx), wheel3: 0) else { return }
            // As a trackpad's, so each is taken as it is and not smoothed into many.
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
            send(event, point, window, input)
        case .keyDown, .keyUp:
            guard (0..<128).contains(input.key), let pid = focus.flatMap({ mine($0) ? $0 : nil }) ?? windows().first?.pid,
                  let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(input.key), keyDown: input.kind == .keyDown) else { return }
            activate(pid)
            event.flags = CGEventFlags(rawValue: UInt64(input.flags))
            // What was typed there, whatever keyboard this Mac has. A shortcut is its key alone.
            let text = Array(input.text.utf16.prefix(20))
            if !text.isEmpty, !text.contains(where: { (0xF700...0xF8FF).contains($0) }), event.flags.isDisjoint(with: [.maskCommand, .maskControl]) {
                event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text)
            }
            event.postToPid(pid)
        case .release:
            release()
        case .size:
            resize(CGSize(width: input.x, height: input.y))
        case .shown, .fresh, .screenshot, .turn, .press: break
        }
    }

    /// A button still down when the person leaves would hold the app in a drag.
    private func release() {
        guard let held else { return }
        self.held = nil
        mouse(AppInput(kind: .up, button: held.button), held.at, held.window)
    }

    private func mouse(_ input: AppInput, _ point: CGPoint, _ window: Window) {
        let right = input.button == 1
        let type: CGEventType = switch input.kind {
        case .down: right ? .rightMouseDown : .leftMouseDown
        case .drag: right ? .rightMouseDragged : .leftMouseDragged
        case .move: .mouseMoved
        default: right ? .rightMouseUp : .leftMouseUp
        }
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: right ? .right : .left) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, min(input.clicks, 5))))
        send(event, point, window, input)
    }

    private func send(_ event: CGEvent, _ point: CGPoint, _ window: Window, _ input: AppInput) {
        guard mine(window.pid), let place = Self.place else { return }
        event.flags = CGEventFlags(rawValue: UInt64(input.flags))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.number))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.number))
        event.setIntegerValueField(CGEventField(rawValue: 51)!, value: Int64(window.number))
        place(event, CGPoint(x: point.x - window.frame.minX, y: point.y - window.frame.minY))
        event.postToPid(window.pid)
    }

    private static func value<T>(_ window: AXUIElement, _ name: String, _ type: AXValueType, _ empty: T) -> T? {
        var found: CFTypeRef?, result = empty
        guard AXUIElementCopyAttributeValue(window, name as CFString, &found) == .success, let found, CFGetTypeID(found) == AXValueGetTypeID(),
              AXValueGetValue(found as! AXValue, type, &result) else { return nil }
        return result
    }

    /// The app's windows as it lists them itself, which leaves out its menus, popovers and tooltips. The main one is first.
    private static func own(_ pid: pid_t) -> [(element: AXUIElement, frame: CGRect)] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var list: CFTypeRef?, main: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &list) == .success, let all = list as? [AXUIElement] else { return [] }
        AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &main)
        let found = all.compactMap { window -> (element: AXUIElement, frame: CGRect)? in
            var hidden: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &hidden)
            guard hidden as? Bool != true, let size = value(window, kAXSizeAttribute, .cgSize, CGSize.zero), let at = value(window, kAXPositionAttribute, .cgPoint, CGPoint.zero) else { return nil }
            return (window, CGRect(origin: at, size: size))
        }
        guard let index = found.firstIndex(where: { item in main.map { CFEqual($0, item.element) } ?? false }) else { return found }
        return [found[index]] + found[..<index] + found[(index + 1)...]
    }

    private func largest() -> pid_t? { windows().max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }?.pid }

    /// Which windows are the app's own, and whether the main one can be given another size.
    func look() -> (own: Set<CGWindowID>, resizable: Bool) {
        guard Self.allowed, let pid = largest() else { return ([], false) }
        let own = Self.own(pid)
        let found = windows().filter { window in
            own.contains { abs($0.frame.minX - window.frame.minX) < 2 && abs($0.frame.minY - window.frame.minY) < 2 && abs($0.frame.width - window.frame.width) < 2 && abs($0.frame.height - window.frame.height) < 2 }
        }
        var can = DarwinBoolean(false)
        let resizable = own.first.map { AXUIElementIsAttributeSettable($0.element, kAXSizeAttribute as CFString, &can) == .success && can.boolValue } ?? false
        return (Set(found.map { CGWindowID($0.number) }), resizable)
    }

    /// Its main window is given what the others leave of the size all of them together should have. It stays on its display.
    private func resize(_ wanted: CGSize) {
        guard wanted.width.isFinite, wanted.height.isFinite, (50...10_000).contains(wanted.width), (50...10_000).contains(wanted.height), let pid = largest() else { return }
        let own = Self.own(pid)
        guard let main = own.first else { return }
        let all = own.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        var display = CGMainDisplayID(), count: UInt32 = 0
        CGGetDisplaysWithPoint(CGPoint(x: main.frame.midX, y: main.frame.midY), 1, &display, &count)
        // Below the menu bar.
        var room = CGDisplayBounds(display)
        room.origin.y += 40
        room.size.height -= 40
        var size = CGSize(width: min(room.width, max(50, wanted.width - all.width + main.frame.width)), height: min(room.height, max(50, wanted.height - all.height + main.frame.height)))
        var place = CGPoint(x: max(room.minX, min(main.frame.minX, room.maxX - size.width)), y: max(room.minY, min(main.frame.minY, room.maxY - size.height)))
        if place != main.frame.origin, let value = AXValueCreate(.cgPoint, &place) { AXUIElementSetAttributeValue(main.element, kAXPositionAttribute as CFString, value) }
        if let value = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(main.element, kAXSizeAttribute as CFString, value) }
    }

    /// An app in the background takes a first click only to come forward, so it is brought there first.
    private func activate(_ pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        func front() -> Bool {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &value) == .success && (value as? Bool) == true
        }
        guard !front() else { return }
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<15 where !front() { usleep(20_000) }
    }
}

/// Lies over the picture and takes the clicks and keys made there.
struct AppInputView: NSViewRepresentable {
    let send: (AppInput) -> Void
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.send = send }

    final class Surface: NSView {
        var send: (AppInput) -> Void = { _ in }
        private var moved = 0.0
        private var down: Set<UInt16> = []
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        // A drag is the app's, never the window's.
        override var mouseDownCanMoveWindow: Bool { false }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved], owner: self))
        }

        private func input(_ kind: AppInput.Kind, _ event: NSEvent, button: Int = 0) -> AppInput {
            let point = convert(event.locationInWindow, from: nil)
            var input = AppInput(kind: kind, x: min(1, max(0, point.x / max(1, bounds.width))), y: min(1, max(0, point.y / max(1, bounds.height))))
            input.button = button
            input.flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue
            return input
        }

        private func press(_ event: NSEvent, _ button: Int) {
            window?.makeFirstResponder(self)
            var input = input(.down, event, button: button)
            input.clicks = event.clickCount
            send(input)
        }
        private func lift(_ event: NSEvent, _ button: Int) {
            var input = input(.up, event, button: button)
            input.clicks = event.clickCount
            send(input)
        }
        /// A few dozen a second is as many as the pictures can show.
        private func pace(_ event: NSEvent) -> Bool {
            guard event.timestamp - moved > 0.02 else { return false }
            moved = event.timestamp
            return true
        }

        override func mouseDown(with event: NSEvent) { press(event, 0) }
        override func mouseUp(with event: NSEvent) { lift(event, 0) }
        override func mouseDragged(with event: NSEvent) { if pace(event) { send(input(.drag, event)) } }
        override func rightMouseDown(with event: NSEvent) { press(event, 1) }
        override func rightMouseUp(with event: NSEvent) { lift(event, 1) }
        override func rightMouseDragged(with event: NSEvent) { if pace(event) { send(input(.drag, event, button: 1)) } }
        override func mouseMoved(with event: NSEvent) { if pace(event) { send(input(.move, event)) } }
        override func scrollWheel(with event: NSEvent) {
            var input = input(.scroll, event)
            let scale = event.hasPreciseScrollingDeltas ? 1.0 : 10
            input.dx = event.scrollingDeltaX * scale
            input.dy = event.scrollingDeltaY * scale
            if abs(input.dx) >= 1 || abs(input.dy) >= 1 { send(input) }
        }

        private func key(_ kind: AppInput.Kind, _ event: NSEvent) {
            var input = AppInput(kind: kind, key: Int(event.keyCode), text: String((event.characters ?? "").prefix(8)))
            input.flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue
            send(input)
            if kind == .keyDown { down.insert(event.keyCode) } else { down.remove(event.keyCode) }
        }
        override func keyDown(with event: NSEvent) { key(.keyDown, event) }
        override func keyUp(with event: NSEvent) { if down.contains(event.keyCode) { key(.keyUp, event) } }

        /// Shortcuts go to the app too once it was clicked. Quit, Hide and the one that brings the sidebars back stay this app's.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard event.type == .keyDown, window?.firstResponder === self, flags.contains(.command),
                  !["q", "h"].contains(event.charactersIgnoringModifiers?.lowercased() ?? ""),
                  !(flags == [.command, .control] && event.charactersIgnoringModifiers?.lowercased() == "s") else { return super.performKeyEquivalent(with: event) }
            key(.keyDown, event)
            // AppKit tells no view when a key pressed with Command is let go.
            key(.keyUp, event)
            return true
        }
    }
}
