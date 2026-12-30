import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
for side in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = side * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let factor = CGFloat(size) / 1024
        NSGraphicsContext.current!.cgContext.scaleBy(x: factor, y: factor)
        let base = NSBezierPath(roundedRect: NSRect(x: 60, y: 60, width: 904, height: 904), xRadius: 211, yRadius: 211)
        NSGradient(starting: NSColor(srgbRed: 0.19, green: 0.62, blue: 1, alpha: 1),
                   ending: NSColor(srgbRed: 0.12, green: 0.19, blue: 0.68, alpha: 1))!.draw(in: base, angle: -70)
        func panel(_ opacity: CGFloat, _ points: [(Int,Int)]) {
            let path = NSBezierPath()
            for (index, pair) in points.enumerated() {
                let point = NSPoint(x: pair.0, y: pair.1)
                if index == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.close()
            NSColor.white.withAlphaComponent(opacity).setFill()
            path.fill()
        }
        panel(1, [(512,849),(817,688),(512,526),(207,688)])
        panel(0.85, [(194,647),(491,487),(491,174),(194,336)])
        panel(0.55, [(533,487),(830,647),(830,336),(533,174)])
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(side)x\(side)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
