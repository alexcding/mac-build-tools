import AppKit
import CoreImage
import IOSurface
import ScreenCaptureKit
import SwiftUI
import os

// Retain the pixel buffer for the lifetime of its read-only surface. ScreenCaptureKit
// may reuse the underlying storage once its consumers release the buffer.
struct DisplayFrame: @unchecked Sendable {
    private let buffer: CVPixelBuffer
    let surface: IOSurfaceRef
    var width: Int { CVPixelBufferGetWidth(buffer) }
    var height: Int { CVPixelBufferGetHeight(buffer) }

    init?(_ buffer: CVPixelBuffer) {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        self.buffer = buffer
        self.surface = surface
    }

    @MainActor private static let context = CIContext(options: [.cacheIntermediates: false])
    @MainActor func thumbnail() -> Data? {
        let scale = min(1, 400 / CGFloat(width))
        let image = CIImage(cvPixelBuffer: buffer).transformed(by: .init(scaleX: scale, y: scale))
        guard let cg = Self.context.createCGImage(image, from: image.extent) else { return nil }
        return try? PreviewServer.encode(cg)
    }
}

// Queue a single UI callback. A newer frame replaces the waiting one, even
// if the screen stops changing before the UI thread gets a chance to draw.
final class LatestFrame<Value: Sendable>: Sendable {
    private let pending = OSAllocatedUnfairLock<Value?>(initialState: nil)

    func put(_ value: Value) -> Bool {
        pending.withLock { slot in
            let needsCallback = slot == nil
            slot = value
            return needsCallback
        }
    }

    func take() -> Value? {
        pending.withLock { slot in
            defer { slot = nil }
            return slot
        }
    }
}

final class DesktopFrames: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    static let interval = CMTime(value: 1, timescale: 60)
    private let latest = LatestFrame<DisplayFrame>()
    private let show: @MainActor @Sendable (DisplayFrame?) -> Void

    init(show: @escaping @MainActor @Sendable (DisplayFrame?) -> Void) { self.show = show }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        DispatchQueue.main.async { self.show(nil) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let buffer = sampleBuffer.imageBuffer, let frame = DisplayFrame(buffer),
              latest.put(frame) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let next = self.latest.take() else { return }
            self.show(next)
        }
    }
}

@MainActor
final class DisplayRenderer {
    weak var layer: CALayer?
    var frame: DisplayFrame? { didSet { present() } }
    func present() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = frame?.surface
        CATransaction.commit()
    }
}

struct DisplayVideo: NSViewRepresentable {
    let renderer: DisplayRenderer
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = CALayer()
        layer.contentsGravity = .resize
        view.layer = layer
        view.wantsLayer = true
        renderer.layer = layer
        renderer.present()
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
