import SwiftUI
import AppKit
import CoreMedia
import CoreVideo
import Foundation
import os
import Testing
import VideoToolbox
@testable import MacBuildTools

@Test func videoPacketsComeTogetherHoweverTheyAreCut() throws {
    let sent: [AppVideoPacket] = [.hello(input: true), .format([Data([1, 2]), Data([3])]), .picture(Data(repeating: 7, count: 70_000), key: true), .picture(Data([9]), key: false), .simulator([Data([4]), Data([5, 6])]), .window(AppWindowSize(width: 640.5, height: 400, resizable: true, asked: 3))]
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
        let output = try #require(await withCheckedContinuation { done in encoder.encode(screen(width, 800, bar: bar)) { done.resume(returning: try? $0.get()) } }, "picture \(step)")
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

/// MBT_TEST_RUN is MAC:RUN, for an app that is open there. It is only looked at.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MBT_TEST_RUN"] != nil)) func anAppCanBeHiddenAndShownAgain() async throws {
    let parts = try #require(ProcessInfo.processInfo.environment["MBT_TEST_RUN"]).split(separator: ":").map(String.init)
    let viewer = AppViewer()
    for round in 1...2 {
        viewer.start(host: parts[0], run: parts[1])
        let began = Date()
        var bytes = 0, first: Int?
        while Date().timeIntervalSince(began) < 12, viewer.size == nil || bytes == 0 {
            try await Task.sleep(for: .milliseconds(20))
            bytes = max(bytes, viewer.stats.bytes)
            if first == nil, viewer.size != nil { first = Int(Date().timeIntervalSince(began) * 1000) }
        }
        print("round", round, "size", viewer.size as Any, "after", first ?? -1, "ms, bytes", bytes, viewer.problem)
        #expect(viewer.size != nil && bytes > 0 && viewer.problem.isEmpty && viewer.layer.sampleBufferRenderer.status != .failed)
        viewer.stop()
        #expect(viewer.size == nil && viewer.stats.bytes == 0)
        try await Task.sleep(for: .milliseconds(300))
    }
}

@Test @MainActor func aPhoneFillsItsOwnWindow() {
    let phone = AppFocus.fit(CGSize(width: 736, height: 1600), phone: true, height: 740, within: CGSize(width: 1512, height: 900))
    #expect(abs(phone.height - 740) < 1 && (305...330).contains(phone.width), "\(phone)")
    let wide = AppFocus.fit(CGSize(width: 2000, height: 1000), phone: false, height: 740, within: CGSize(width: 900, height: 900))
    #expect(wide.width <= 901 && wide.height < 560, "\(wide)")
    #expect(AppFocus.fit(CGSize(width: 20, height: 400), phone: false, height: 200, within: CGSize(width: 900, height: 900)) == AppBar.least)
    // A Mac app that fits is as large as it is there, and one that doesn't is made smaller.
    let around = AppFocus.around(false), screen = CGSize(width: 1512, height: 900)
    #expect(AppFocus.fit(CGSize(width: 800, height: 500), phone: false, height: 400, within: screen, natural: true) == CGSize(width: 800 + around.width, height: 500 + around.height))
    #expect(AppFocus.fit(CGSize(width: 3000, height: 500), phone: false, height: 400, within: screen, natural: true).width <= 1513)
    let side = AppFocus.fit(CGSize(width: 1600, height: 736), phone: true, height: 740, within: CGSize(width: 1512, height: 900))
    #expect(side.width > 600 && side.width < 720 && side.height < 440, "\(side)")
    // The middle of the left edge of one on its left side is the middle of its top.
    let event = AppViewer.upright(AppInput(kind: .scroll, x: 0, y: 0.5, dx: 3, dy: 5))
    #expect(event.x == 0.5 && event.y == 0 && event.dx == -5 && event.dy == 3)
    // Red at its top left corner, which is at the bottom left once it lies on its left side.
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    for x in 0..<4 { for y in 0..<8 { rep.setColor(NSColor(deviceRed: x == 0 && y == 0 ? 1 : 0, green: 0, blue: 1, alpha: 1), atX: x, y: y) } }
    let turned = AppViewer.turn(rep.representation(using: .png, properties: [:])!, true).flatMap { $0.tiffRepresentation }.flatMap(NSBitmapImageRep.init(data:))
    #expect(turned?.pixelsWide == 8 && turned?.pixelsHigh == 4 && (turned?.colorAt(x: 0, y: 3)?.redComponent ?? 0) > 0.8 && (turned?.colorAt(x: 0, y: 0)?.redComponent ?? 1) < 0.3)
    let focus = AppFocus()
    focus.showing = "A"
    focus.size = CGSize(width: 1, height: 2)
    focus.alone = true
    focus.showing = nil
    #expect(!focus.alone && focus.size == nil)
}

/// With MBT_TEST_RUN and MBT_PAGES, the real window around the real app, which is never brought to the front.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MBT_TEST_RUN"] != nil && ProcessInfo.processInfo.environment["MBT_PAGES"] != nil)) func anAppHasTheWindowToItself() async throws {
    _ = NSApplication.shared
    let run = try #require(ProcessInfo.processInfo.environment["MBT_TEST_RUN"]?.split(separator: ":").last.map(String.init)), pages = ProcessInfo.processInfo.environment["MBT_PAGES"]!
    let focus = AppFocus(), store = RunStore()
    await store.load()
    let project = store.runs.first { $0.id == run }?.repository
    let window = NSWindow(contentViewController: NSHostingController(rootView: Dashboard(store: store, focus: focus, page: project.map { .project($0) } ?? .run(run))))
    window.isReleasedWhenClosed = false
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.styleMask.insert(.fullSizeContentView)
    window.setContentSize(NSSize(width: 1120, height: 740))
    window.orderBack(nil)
    defer { window.close() }
    typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    let capture = unsafeBitCast(try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
    func save(_ name: String) throws {
        let image = try #require(capture(.null, 8, UInt32(window.windowNumber), 1)?.takeRetainedValue())
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(pages)/alone-\(name).png"))
    }
    try await Task.sleep(for: .milliseconds(500))
    let before = window.frame
    focus.showing = run
    for _ in 0..<200 where focus.size == nil { try await Task.sleep(for: .milliseconds(30)) }
    #expect(focus.size != nil)
    try await Task.sleep(for: .milliseconds(1500))
    try save("with")
    window.setContentSize(NSSize(width: 850, height: 590))
    try await Task.sleep(for: .milliseconds(500))
    try save("small")
    window.setFrame(before, display: true)
    for key in ["sidebarHidden", "appDetails"] { UserDefaults.standard.set(key == "sidebarHidden", forKey: key) }
    try await Task.sleep(for: .milliseconds(500))
    try save("slim")
    for key in ["sidebarHidden", "appDetails"] { UserDefaults.standard.removeObject(forKey: key) }
    try await Task.sleep(for: .milliseconds(300))
    focus.alone = true
    try await Task.sleep(for: .milliseconds(1200))
    print("alone", window.frame.size)
    // What a click in the bar reaches: its buttons, not the empty toolbar over them.
    let frame = try #require(window.contentView?.superview)
    for x in [window.frame.width - 30, window.frame.width - 60, 130] { print("at", Int(x), type(of: frame.hitTest(CGPoint(x: x, y: window.frame.height - 26)) ?? frame)) }
    print("close", window.standardWindowButton(.closeButton)!.convert(window.standardWindowButton(.closeButton)!.bounds, to: nil), "height", window.frame.height)
    try save("only")
    // As if the other Mac had turned it.
    try #require(focus.phone).turned = true
    try await Task.sleep(for: .milliseconds(1200))
    try save("side")
    #expect(window.frame.width > window.frame.height, "\(window.frame)")
    try #require(focus.phone).turned = false
    try await Task.sleep(for: .milliseconds(1200))
    #expect(window.frame.width < 420 && window.frame.height > 700, "\(window.frame)")
    #expect(window.frame.width < 420 && window.frame.height <= before.height + 1)
    focus.alone = false
    try await Task.sleep(for: .milliseconds(1200))
    #expect(abs(window.frame.width - before.width) < 2 && abs(window.frame.height - before.height) < 2, "\(window.frame)")
    focus.alone = true
    try await Task.sleep(for: .milliseconds(600))
    focus.showing = nil
    try await Task.sleep(for: .milliseconds(1200))
    #expect(!focus.alone && abs(window.frame.width - before.width) < 2, "hiding the app brings the window back")
    try save("after")
    // From the menu, with the window closed: it comes up in the phone's size at once, and is back to its own once closed.
    window.orderOut(nil)
    focus.open(try #require(store.runs.first { $0.id == run }))
    window.contentView?.layoutSubtreeIfNeeded()
    focus.place(animate: false)
    let small = window.frame.size
    window.orderBack(nil)
    #expect(small.width < 420 && small.height > 700, "\(small)")
    for _ in 0..<200 where focus.size == nil { try await Task.sleep(for: .milliseconds(30)) }
    try await Task.sleep(for: .milliseconds(1200))
    #expect(focus.alone && focus.size != nil && abs(window.frame.width - small.width) < 12, "\(window.frame) \(small)")
    try save("menu")
    focus.close()
    try await Task.sleep(for: .milliseconds(600))
    #expect(!focus.alone && abs(window.frame.width - before.width) < 2, "\(window.frame)")
}

@Test func aSimulatorsPicturesAreShownAtOnceToo() throws {
    var made: VTCompressionSession?
    VTCompressionSessionCreate(allocator: nil, width: 640, height: 1280, codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil,
                               compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made)
    let session = try #require(made)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    var decoder = AppVideoDecoder()
    for step in 0..<6 {
        let encoded = OSAllocatedUnfairLock<CMSampleBuffer?>(uncheckedState: nil)
        VTCompressionSessionEncodeFrame(session, imageBuffer: screen(640, 1280, bar: 100 + step * 40), presentationTimeStamp: CMTime(value: Int64(step), timescale: 60), duration: .invalid,
                                        frameProperties: nil, infoFlagsOut: nil) { _, _, sample in encoded.withLockUnchecked { $0 = sample } }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let sample = try #require(encoded.withLockUnchecked { $0 }), key = step == 0
        // As the helper sends it: the header, then each part after a start code.
        func record(_ parts: [Data]) -> Data { Data([0x46, 0x53, 1, key ? 1 : 0] + [UInt8](repeating: 0, count: 12) + [3] + Array("abc".utf8)) + parts.reduce(Data()) { $0 + [0, 0, 0, 1] + $1 } }
        if key {
            let sent = record(sample.formatDescription!.parameterSets.map { Data($0) })
            try decoder.take(try #require(SimulatorCapture.units(sent)).units, simulator: true)
        }
        let block = try sample.dataBuffer!.dataBytes()
        var parts: [Data] = [], at = 0
        while at + 4 <= block.count {
            let size = block[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
            parts.append(Data(block[(at + 4)..<(at + 4 + size)]))
            at += 4 + size
        }
        let got = try #require(SimulatorCapture.units(record(parts)))
        #expect(got.key == key && got.units == parts)
        let shown = try decoder.sample(got.units.reduce(Data()) { $0 + AppVideoPacket.length($1.count) + $1 }, key: key)
        #expect(shown.imageBuffer.map(CVPixelBufferGetHeight) == 1280, "picture \(step) at once")
    }
    #expect(SimulatorCapture.units(Data([1, 2, 3])) == nil)
}

/// MBT_TEST_APP is a folder with Probe.app's program in it, one window of 640 by 420 that can't be under 320 by 240, and is fixed with "fixed". It is started here, behind everything.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MBT_TEST_APP"] != nil), .serialized, arguments: [false, true]) func anAppAndItsWindowHaveOneSize(fixed: Bool) async throws {
    _ = NSApplication.shared
    let folder = try #require(ProcessInfo.processInfo.environment["MBT_TEST_APP"]) + (fixed ? "/fixed" : "/free"), probe = Process()
    probe.executableURL = URL(fileURLWithPath: folder + "/Probe")
    probe.arguments = fixed ? ["fixed"] : []
    try probe.run()
    defer { probe.terminate() }
    let viewer = AppViewer(), focus = AppFocus(), window = NSWindow(contentRect: CGRect(x: 200, y: 200, width: 1120, height: 740), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.orderBack(nil)
    defer { window.close(); viewer.stop() }
    focus.window = window
    focus.viewer = viewer
    viewer.command = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path + "/.build/debug/MacBuildTools", "_app-live", folder]
    viewer.start(host: "", run: "")
    func settle(_ done: () -> Bool) async throws { for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) } }
    try await settle { viewer.window != nil && viewer.size != nil }
    // Whether it can be resized is known a moment after its size.
    try await Task.sleep(for: .milliseconds(1300))
    let first = try #require(viewer.window)
    #expect(first.resizable == !fixed, "\(first)")
    focus.showing = "A"
    focus.size = viewer.size
    focus.app = first
    focus.alone = true
    focus.place(animate: false)
    let around = AppFocus.around(false)
    func matches() -> Bool { viewer.window.map { abs(window.frame.width - $0.width - around.width) < 2 && abs(window.frame.height - $0.height - around.height) < 2 } ?? false }
    #expect(matches() && window.styleMask.contains(.resizable) == !fixed, "\(window.frame) \(first)")
    for (wanted, least) in [(CGSize(width: 900, height: 640), false), (CGSize(width: 340, height: 300), true)] where !fixed {
        window.setContentSize(wanted)
        let asked = Date(), number = viewer.window?.asked ?? 0
        // The end of a drag most often asks again for what was just asked.
        focus.resized(ended: true)
        focus.resized(ended: true)
        try await settle { (viewer.window?.asked ?? 0) >= number + 2 }
        print("resized to", viewer.window as Any, "in", Int(Date().timeIntervalSince(asked) * 1000), "ms, picture", viewer.size as Any)
        let now = try #require(viewer.window)
        if least { #expect(now.width >= 320 && now.height >= 240) } else { #expect(abs(now.width - (900 - around.width)) < 2, "\(now)") }
        focus.app = now
        focus.follow()
        #expect(matches(), "\(window.frame) \(now)")
        try await settle { viewer.size.map { abs($0.width / $0.height - now.width / now.height) < 0.02 } ?? false }
        #expect(viewer.size.map { abs($0.width / $0.height - now.width / now.height) < 0.02 } == true, "the picture has the new size")
    }
    if !fixed {
        // A popover that reaches out of the window is in the picture, and changes no size.
        let before = viewer.window, wide = viewer.size?.width ?? 0
        kill(probe.processIdentifier, SIGUSR1)
        try await settle { (viewer.size?.width ?? 0) > wide + 20 }
        try await Task.sleep(for: .milliseconds(1300))
        #expect((viewer.size?.width ?? 0) > wide + 20 && viewer.window == before, "\(viewer.size as Any) \(viewer.window as Any)")
    }
    focus.close()
    focus.place(animate: false)
    #expect(window.frame.width == 1120 && window.styleMask.contains(.resizable))
}
