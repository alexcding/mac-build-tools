import AppKit

/// Drives a detached AppKit hierarchy using view-local coordinates. No events
/// are posted to WindowServer, the application event queue or the HID system.
@MainActor
public final class OffscreenView {
    public enum InputError: Error {
        case attachedView, invalidSize, unsupportedControl, disabled, noTextFocus, renderingFailed
    }

    private let root: NSView
    private weak var focus: NSTextField?
    public private(set) var pointer: CGPoint?

    public init(_ view: NSView) throws {
        guard view.superview == nil, view.window == nil else { throw InputError.attachedView }
        guard view.bounds.width > 0, view.bounds.height > 0 else { throw InputError.invalidSize }
        root = view
    }

    private func layout() throws {
        guard root.superview == nil, root.window == nil else { throw InputError.attachedView }
        root.layoutSubtreeIfNeeded()
    }

    /// Coordinates are measured from the top left in points.
    public func click(x: CGFloat, y: CGFloat) throws {
        try layout()
        focus = nil
        let bounds = root.bounds
        let point = CGPoint(x: bounds.minX + x, y: root.isFlipped ? bounds.minY + y : bounds.maxY - y)
        guard bounds.contains(point), let hit = root.hitTest(root.convert(point, to: nil)) else {
            throw InputError.unsupportedControl
        }
        pointer = point
        var candidate: NSView? = hit
        while let control = candidate {
            if let button = control as? NSButton {
                guard button.isEnabled else { throw InputError.disabled }
                // A nil target can route an action to the host's first responder.
                guard button.target != nil, button.action != nil else { throw InputError.unsupportedControl }
                button.performClick(nil)
                return
            }
            if let field = control as? NSTextField, !(field is NSSecureTextField) {
                guard field.isEnabled && field.isEditable else { throw InputError.disabled }
                focus = field
                return
            }
            candidate = control.superview
        }
        throw InputError.unsupportedControl
    }

    /// Appends text to the focused field and delivers its change notification.
    /// This models field edits without opening a system field editor or IME.
    public func type(_ text: String) throws {
        try layout()
        guard let field = focus, field.isDescendant(of: root), field.isEnabled,
              field.isEditable, !field.isHiddenOrHasHiddenAncestor else { throw InputError.noTextFocus }
        field.stringValue += text
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
    }

    public func snapshot() throws -> Data {
        try layout()
        guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else {
            throw InputError.renderingFailed
        }
        root.cacheDisplay(in: root.bounds, to: bitmap)
        var output = bitmap
        if let point = pointer {
            let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
            guard let source = bitmap.cgImage,
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw InputError.renderingFailed
            }
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            context.scaleBy(x: CGFloat(width) / root.bounds.width, y: CGFloat(height) / root.bounds.height)
            let x = point.x - root.bounds.minX
            let y = root.isFlipped ? root.bounds.maxY - point.y : point.y - root.bounds.minY
            let dot = CGRect(x: x - 7, y: y - 7, width: 14, height: 14)
            context.setFillColor(NSColor.systemOrange.cgColor)
            context.fillEllipse(in: dot)
            context.setStrokeColor(NSColor.white.cgColor)
            context.setLineWidth(2)
            context.strokeEllipse(in: dot)
            guard let image = context.makeImage() else { throw InputError.renderingFailed }
            output = NSBitmapImageRep(cgImage: image)
        }
        guard let data = output.representation(using: .png, properties: [:]) else { throw InputError.renderingFailed }
        return data
    }

    /// Opt-in preview. Each session overwrites a single frame in its own scratch directory.
    public func publish() throws {
        guard let path = ProcessInfo.processInfo.environment["TESTRELAY_FRAME"] else { return }
        let temp = URL(fileURLWithPath: path + "." + UUID().uuidString)
        try snapshot().write(to: temp, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard rename(temp.path, path) == 0 else { throw InputError.renderingFailed }
    }
}
