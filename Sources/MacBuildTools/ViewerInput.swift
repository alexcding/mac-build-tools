import AppKit
import SwiftUI

struct ViewerInput: NSViewRepresentable {
    let desktop: VirtualDesktop

    func makeNSView(context: Context) -> InputSurface {
        let view = InputSurface()
        view.desktop = desktop
        return view
    }

    func updateNSView(_ view: InputSurface, context: Context) {}

    static func dismantleNSView(_ view: InputSurface, coordinator: ()) {
        view.releaseInput()
    }
}

/// AppKit delivers events only inside the scaled image. No global monitors,
/// pointer warps, or input grabs. Escape returns keyboard focus to the viewer.
@MainActor
final class InputSurface: NSView, NSTextViewDelegate {
    weak var desktop: VirtualDesktop?
    private var down: CGPoint?
    private var dragging = false
    private var nextDrag = ContinuousClock.now
    private var lastDrag: CGPoint?
    private var selected = false
    private var editing: NSTextView?
    private var editBox: CGRect?
    private var multiline = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        super.viewWillMove(toWindow: newWindow)
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(lostFocus),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
        }
    }

    @objc private func lostFocus() { releaseInput() }

    nonisolated static func normalized(_ p: CGPoint, size: CGSize) -> CGPoint? {
        guard size.width > 0, size.height > 0, p.x.isFinite, p.y.isFinite else { return nil }
        return CGPoint(x: min(0.99999, max(0, p.x / size.width)),
                       y: min(0.99999, max(0, p.y / size.height)))
    }

    private func point(_ event: NSEvent) -> CGPoint? {
        Self.normalized(convert(event.locationInWindow, from: nil), size: bounds.size)
    }

    override func mouseDown(with event: NSEvent) {
        closeEditor()
        window?.makeFirstResponder(self)
        selected = false
        down = point(event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down, let p = point(event), let desktop else { return }
        if !dragging {
            guard hypot((down.x - p.x) * bounds.width, (down.y - p.y) * bounds.height) > 3 else { return }
            dragging = true
            desktop.beginDrag(down)
            nextDrag = .now
            lastDrag = nil
        }
        // AX round trips are synchronous. Limit intermediate title bar and
        // slider updates to the stream rate, then commit the mouse-up position.
        guard ContinuousClock.now >= nextDrag, p != lastDrag else { return }
        nextDrag = .now.advanced(by: .microseconds(16667))
        lastDrag = p
        desktop.drag(p)
    }

    override func mouseUp(with event: NSEvent) {
        defer { down = nil; dragging = false }
        guard down != nil, let p = point(event), let desktop else { return }
        if dragging {
            if lastDrag != p { desktop.drag(p) }
            desktop.endDrag()
            return
        }
        let result = desktop.select(p)
        selected = result.accepted
        if let field = result.field { openEditor(field, event: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        closeEditor()
        selected = false
        if let p = point(event) { desktop?.showMenu(p) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let point = point(event) else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 32
        desktop?.scroll(point, dx: event.scrollingDeltaX * scale, dy: event.scrollingDeltaY * scale)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { releaseInput(); return }
        guard selected, window?.isKeyWindow == true, window?.firstResponder === self else { return }
        desktop?.sendKey(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Close Window is for this app's own windows. In a viewer it is the key of the app shown there.
        guard selected, event.type == .keyDown, window?.isKeyWindow == true, window?.firstResponder === self,
              event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "w" else { return super.performKeyEquivalent(with: event) }
        desktop?.sendKey(event)
        return true
    }

    func releaseInput() {
        closeEditor()
        selected = false
        down = nil
        if dragging { desktop?.endDrag() }
        dragging = false
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
    }

    private func openEditor(_ field: DesktopApp.Editor, event: NSEvent) {
        let view = NSTextView(frame: .zero)
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = !field.multiline
        view.textContainer?.widthTracksTextView = field.multiline
        view.string = field.value
        view.isAutomaticLinkDetectionEnabled = false
        view.delegate = self
        view.wantsLayer = true
        view.layer?.cornerRadius = 4
        view.layer?.borderWidth = 1.5
        view.layer?.borderColor = NSColor.controlAccentColor.cgColor
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.documentView = view
        addSubview(scroll)
        editing = view
        editBox = field.frame
        multiline = field.multiline
        layoutEditor()
        window?.makeFirstResponder(view)
        let hit = view.characterIndexForInsertion(at: view.convert(event.locationInWindow, from: nil))
        view.setSelectedRange(NSRange(location: min(hit, (field.value as NSString).length), length: 0))
        if event.clickCount >= 2 { view.selectAll(nil) }
    }

    override func layout() {
        super.layout()
        layoutEditor()
    }

    private func layoutEditor() {
        guard let view = editing, let box = editBox, let scroll = view.enclosingScrollView else { return }
        let scale = bounds.width / 1440
        let rect = CGRect(x: box.minX * scale, y: box.minY * scale,
                          width: box.width * scale, height: max(22, box.height * scale))
        scroll.frame = rect.intersection(bounds)
        view.font = NSFont.systemFont(ofSize: max(12, 14 * scale))
        view.textContainerInset = CGSize(width: 1, height: 3)
        view.minSize = scroll.contentSize
        view.maxSize = CGSize(width: multiline ? scroll.contentSize.width : 1_000_000, height: 1_000_000)
        view.setFrameSize(scroll.contentSize)
        view.isVerticallyResizable = multiline
    }

    private func closeEditor() {
        guard let view = editing else { return }
        editing = nil
        editBox = nil
        view.delegate = nil
        if window?.firstResponder === view { window?.makeFirstResponder(self) }
        view.enclosingScrollView?.removeFromSuperview()
    }

    func textDidChange(_ notification: Notification) {
        guard let view = editing, !view.hasMarkedText() else { return }
        if desktop?.type(view.string) != true { closeEditor(); selected = false }
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            releaseInput()
            return true
        case #selector(NSResponder.insertNewline(_:)) where !multiline:
            closeEditor()
            desktop?.submit()
            return true
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            closeEditor()
            if let event = NSApp.currentEvent { desktop?.sendKey(event) }
            return true
        default: return false
        }
    }
}

extension InputSurface {
    // Exercise the viewer at half scale, without putting the test harness on
    // a screen or injecting anything into the global event queue.
    static func check(_ desktop: VirtualDesktop, child: DesktopApp, rect: CGRect) throws {
        let size = CGSize(width: 720, height: 450)
        let host = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                            backing: .buffered, defer: false)
        let surface = InputSurface(frame: CGRect(origin: .zero, size: size))
        host.contentView = surface
        surface.desktop = desktop
        defer { surface.releaseInput() }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            let location = CGPoint(x: (point.x - child.bounds.minX) / 2,
                                   y: size.height - (point.y - child.bounds.minY) / 2)
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                                 windowNumber: host.windowNumber, context: nil, eventNumber: 1,
                                                 clickCount: 1, pressure: 1) else { throw Failure("Cannot create local test event.") }
            return event
        }
        let from = CGPoint(x: rect.midX, y: rect.minY + 13)
        let to = CGPoint(x: from.x + 48, y: from.y + 22)
        surface.mouseDown(with: try mouse(.leftMouseDown, from))
        surface.mouseDragged(with: try mouse(.leftMouseDragged, to))
        surface.mouseUp(with: try mouse(.leftMouseUp, to))
        guard let moved = try child.placeWindows(), moved.minX == rect.minX + 48 else {
            throw Failure("Title bar drag failed. \(desktop.status)")
        }
        let field = CGPoint(x: moved.minX + 75, y: moved.maxY - 130)
        surface.mouseDown(with: try mouse(.leftMouseDown, field))
        surface.mouseUp(with: try mouse(.leftMouseUp, field))
        guard let view = surface.editing, host.firstResponder === view else {
            throw Failure("Direct keyboard focus failed. \(desktop.status)")
        }
        view.insertText("Hellx", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.deleteBackward(nil)
        view.insertText("o", replacementRange: NSRange(location: NSNotFound, length: 0))
        guard try child.value(at: field) == "Hello" else { throw Failure("Keyboard editing failed. \(desktop.status)") }
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        report("Viewer input · Moved window, clicked field, typed, deleted, submitted with Return")
    }
}
