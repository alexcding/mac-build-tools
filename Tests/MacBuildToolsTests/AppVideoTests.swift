import CoreMedia
import CoreVideo
import Foundation
import os
import Testing
import VideoToolbox
@testable import MacBuildTools

@Test func videoPacketsComeTogetherHoweverTheyAreCut() throws {
    let sent: [AppVideoPacket] = [.hello(input: true), .format([Data([1, 2]), Data([3])]), .picture(Data(repeating: 7, count: 70_000), key: true), .picture(Data([9]), key: false)]
    let bytes = sent.reduce(Data()) { $0 + $1.bytes }
    for step in [1, 7, 4096, bytes.count] where step > 1 || bytes.count < 80_000 {
        var reader = AppVideoPacket.Reader(), got: [AppVideoPacket] = [], at = 0
        // One at a time only for the small ones at the start.
        while at < bytes.count {
            let size = at < 40 ? step : max(step, 4096)
            got += try reader.read(bytes.subdata(in: at..<min(at + size, bytes.count)))
            at += size
        }
        #expect(got == sent)
    }
    var reader = AppVideoPacket.Reader()
    #expect(try reader.read(Data([0, 0, 0, 2, 99, 0]) + AppVideoPacket.hello(input: false).bytes) == [.hello(input: false)], "a later version's is passed over")
    var broken = AppVideoPacket.Reader()
    #expect(throws: (any Error).self) { try broken.read(Data([0xFF, 0, 0, 0, 1])) }
}

private func screen(_ width: Int, _ height: Int, bar: Int) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    let made = buffer!
    CVPixelBufferLockBaseAddress(made, [])
    for plane in 0..<2 {
        let base = CVPixelBufferGetBaseAddressOfPlane(made, plane)!, row = CVPixelBufferGetBytesPerRowOfPlane(made, plane), rows = CVPixelBufferGetHeightOfPlane(made, plane)
        memset(base, plane == 0 ? 220 : 128, row * rows)
        if plane == 0 { for y in 0..<rows { memset(base + y * row + bar, 30, 40) } }
    }
    CVPixelBufferUnlockBaseAddress(made, [])
    return made
}

@Test func aPictureIsEncodedSentAndShownAgainAtOnce() async throws {
    let encoder = AppVideoEncoder()
    var reader = AppVideoPacket.Reader(), decoder = AppVideoDecoder(), session: VTDecompressionSession?
    var slowest = 0.0, keys = 0, largest = 0
    for step in 0..<30 {
        // The window grows half way, which starts again with a picture that needs none before it.
        let width = step < 15 ? 1280 : 1440, bar = 100 + step * 16
        let began = Date()
        let output = try #require(await withCheckedContinuation { done in encoder.encode(screen(width, 800, bar: bar)) { done.resume(returning: $0) } }, "picture \(step)")
        slowest = max(slowest, step % 15 == 0 ? 0 : Date().timeIntervalSince(began))
        if step % 15 != 0 { largest = max(largest, output.data.count) }
        #expect(output.key == (step % 15 == 0) && output.sets.isEmpty != output.key)
        var bytes = output.key ? AppVideoPacket.format(output.sets).bytes : Data()
        bytes += AppVideoPacket.picture(output.data, key: output.key).bytes
        for packet in try reader.read(bytes) {
            switch packet {
            case .format(let sets):
                try decoder.take(sets)
                session = nil
            case .picture(let data, let key):
                keys += key ? 1 : 0
                let sample = try decoder.sample(data, key: key)
                if session == nil { VTDecompressionSessionCreate(allocator: nil, formatDescription: sample.formatDescription!, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session) }
                let light = OSAllocatedUnfairLock(initialState: (bar: 0, beside: 0))
                VTDecompressionSessionDecodeFrame(try #require(session), sampleBuffer: sample, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
                    guard let image else { return }
                    CVPixelBufferLockBaseAddress(image, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
                    let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)! + 400 * CVPixelBufferGetBytesPerRowOfPlane(image, 0)
                    let seen = (Int(base.load(fromByteOffset: bar + 20, as: UInt8.self)), Int(base.load(fromByteOffset: bar + 90, as: UInt8.self)))
                    light.withLock { $0 = seen }
                }
                VTDecompressionSessionWaitForAsynchronousFrames(session!)
                let seen = light.withLock { $0 }
                #expect(seen.bar < 70 && seen.beside > 180, "picture \(step) shows the bar where it is now, \(seen)")
            default: break
            }
        }
        #expect(decoder.size == CGSize(width: width, height: 800))
    }
    #expect(keys == 2)
    print("slowest to encode, ms:", Int(slowest * 1000), "largest after the first, bytes:", largest)
}

@Test func theVideoIsAsSharpAsTheDisplayAndNeverTooLarge() {
    let small = AppCapture.configuration(CGRect(x: 10, y: 20, width: 441, height: 271), scale: 2)
    #expect(small.width == 882 && small.height == 542)
    let wide = AppCapture.configuration(CGRect(x: 0, y: 0, width: 3000, height: 1501), scale: 2)
    #expect(wide.width == 2560 && wide.height == 1280)
}

/// MBT_TEST_VIEW is a paired Mac's name, with a run that has an app open there. Its window is 900 wide, then wider.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MBT_TEST_VIEW"] != nil)) func anOpenAppIsShownLive() async throws {
    let viewer = AppViewer()
    viewer.start(host: try #require(ProcessInfo.processInfo.environment["MBT_TEST_VIEW"]), run: "RUN")
    var sizes: [CGSize] = []
    let began = Date()
    while Date().timeIntervalSince(began) < 9 {
        if let size = viewer.size, size != sizes.last { sizes.append(size); print("size", size, "after", Int(Date().timeIntervalSince(began) * 1000), "ms") }
        try await Task.sleep(for: .milliseconds(10))
    }
    print("input", viewer.takesInput, "problem", viewer.problem, "renderer", viewer.layer.sampleBufferRenderer.status.rawValue, viewer.layer.sampleBufferRenderer.error as Any)
    #expect(sizes.count >= 3 && viewer.problem.isEmpty && viewer.layer.sampleBufferRenderer.status == .rendering)
    viewer.stop()
}
