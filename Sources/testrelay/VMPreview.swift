import AppKit
import Virtualization

/// One picture of each image's desktop, taken by itself the first time the image runs.
/// Never retaken: a later one could show what someone did in a copy that is gone.
enum VMPreview {
    static let folder = RunnerLocations.file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Previews")

    static func file(_ image: String) -> URL { folder.appendingPathComponent(image + ".jpg") }

    static func load(_ image: VMImage) -> NSImage? {
        let url = file(image.name)
        // An image added later under the same name is another Mac.
        guard let taken = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              taken.timeIntervalSince1970 > (image.added ?? 0), let data = try? Data(contentsOf: url) else { return nil }
        return NSImage(data: data)
    }

    static func save(_ picture: CGImage, for image: String) throws {
        guard let data = NSBitmapImageRep(cgImage: picture).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: file(image), options: .atomic)
    }

    /// False for the black screen and the Apple logo while macOS starts.
    static func showsDesktop(_ picture: CGImage) -> Bool {
        var pixels = [UInt8](repeating: 0, count: 256)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(picture, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        return drawn && pixels.filter { $0 > 24 }.count > 128
    }

    /// The view as the window server shows it. The guest's screen is drawn outside this process.
    @MainActor static func capture(_ view: NSView) -> CGImage? {
        typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let window = view.window, window.isVisible, window.windowNumber > 0, !view.bounds.isEmpty,
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: Create.self)
        // This window alone, without its shadow.
        guard let shot = create(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue() else { return nil }
        let scale = CGFloat(shot.width) / window.frame.width
        let place = view.convert(view.bounds, to: nil)
        return shot.cropping(to: CGRect(x: place.minX * scale, y: (window.frame.height - place.maxY) * scale,
                                        width: place.width * scale, height: place.height * scale).integral)
    }
}
