import AVFoundation
import CoreMedia
import os
import VideoToolbox

struct AppWindowSize: Codable, Equatable, Sendable {
    var width: Double, height: Double
    /// Whether its main window can be given another size.
    var resizable: Bool
    /// The last size asked for that this one comes after.
    var asked = 0
    var size: CGSize { CGSize(width: width, height: height) }
}

/// What goes between two Macs while one shows an app open on the other: a length, a kind and its bytes.
enum AppVideoPacket: Equatable, Sendable {
    /// Said at first and now and then, so silence means the other Mac is gone. Whether it takes clicks and keys.
    case hello(input: Bool)
    /// What a decoder has to know before the first picture.
    case format([Data])
    /// key: one that needs none before it.
    case picture(Data, key: Bool)
    /// The same as format, for a simulator's H.264.
    case simulator([Data])
    /// Whether a simulator lies on its left side. Its pictures stay upright, and are turned where they are shown.
    case turned(Bool)
    /// A PNG of a simulator's whole screen, as it was asked for.
    case screenshot(Data)
    /// A Mac app's windows together, in points.
    case window(AppWindowSize)

    static let limit = 16 << 20

    var bytes: Data {
        var body = Data()
        switch self {
        case .hello(let input): body += [1, input ? 1 : 0]
        case .format(let sets):
            body.append(2)
            for set in sets { body += Self.length(set.count) + set }
        case .simulator(let sets):
            body.append(5)
            for set in sets { body += Self.length(set.count) + set }
        case .turned(let turned): body += [6, turned ? 1 : 0]
        case .screenshot(let data):
            body.append(7)
            body += data
        case .window(let window):
            body.append(8)
            body += (try? JSONEncoder().encode(window)) ?? Data()
        case .picture(let data, let key):
            body.append(key ? 3 : 4)
            body += data
        }
        return Self.length(body.count) + body
    }

    /// To this process's output. Whoever reads it may be gone, and then nothing is left to do.
    func write() {
        bytes.withUnsafeBytes { bytes in
            var rest = bytes[...]
            while !rest.isEmpty {
                let count = Darwin.write(STDOUT_FILENO, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                rest = rest.dropFirst(count)
            }
        }
    }

    static func length(_ count: Int) -> Data { withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) } }

    /// Puts packets together from bytes as they come.
    struct Reader {
        private var pending = Data()

        mutating func read(_ data: Data) throws -> [AppVideoPacket] {
            pending.append(data)
            var packets: [AppVideoPacket] = []
            while let count = Self.count(pending) {
                guard count > 0, count <= limit else { throw CocoaError(.coderReadCorrupt) }
                guard pending.count >= 4 + count else { break }
                let body = Data(pending.dropFirst(4).prefix(count))
                pending = Data(pending.dropFirst(4 + count))
                if let packet = try Self.packet(body) { packets.append(packet) }
            }
            return packets
        }

        private static func count(_ data: Data) -> Int? {
            data.count < 4 ? nil : data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        }

        private static func packet(_ body: Data) throws -> AppVideoPacket? {
            var rest = body.dropFirst()
            switch body[0] {
            case 1: return .hello(input: rest.first == 1)
            case 2, 5:
                var sets: [Data] = []
                while !rest.isEmpty {
                    guard let count = count(Data(rest)), count > 0, rest.count >= 4 + count else { throw CocoaError(.coderReadCorrupt) }
                    sets.append(Data(rest.dropFirst(4).prefix(count)))
                    rest = rest.dropFirst(4 + count)
                }
                return body[0] == 2 ? .format(sets) : .simulator(sets)
            case 3, 4: return .picture(Data(rest), key: body[0] == 3)
            case 6: return .turned(rest.first == 1)
            case 7: return .screenshot(Data(rest))
            case 8: return (try? JSONDecoder().decode(AppWindowSize.self, from: Data(rest))).map { .window($0) }
            // A later version's.
            default: return nil
            }
        }
    }
}

/// Apple's hardware HEVC in the mode made for calls: each picture comes out at once and needs only those before it.
final class AppVideoEncoder {
    struct Output: Sendable { let sets: [Data], data: Data, key: Bool }
    enum Problem: Error {
        /// Over its share for now. The next one may pass.
        case leftOut
        /// The encoder is gone, as after sleep. Only a new one helps.
        case failed
    }

    private var session: VTCompressionSession?
    private var size = CMVideoDimensions(width: 0, height: 0)
    private var count: Int64 = 0
    static let rate: Int32 = 60

    deinit { if let session { VTCompressionSessionInvalidate(session) } }

    /// The next picture needs none before it.
    func restart() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
    }

    func encode(_ buffer: CVPixelBuffer, done: @escaping @Sendable (Result<Output, Problem>) -> Void) {
        let next = CMVideoDimensions(width: Int32(CVPixelBufferGetWidth(buffer)), height: Int32(CVPixelBufferGetHeight(buffer)))
        if session == nil || next.width != size.width || next.height != size.height {
            restart()
            size = next
            let fast = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
            // Without that mode, as on a Mac whose encoder has none, the rest still holds.
            for specification in [fast, nil] where session == nil {
                VTCompressionSessionCreate(allocator: nil, width: next.width, height: next.height, codecType: kCMVideoCodecType_HEVC,
                                           encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                           outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            }
            if let session {
                VTSessionSetProperties(session, propertyDictionary: [
                    kVTCompressionPropertyKey_RealTime: true,
                    kVTCompressionPropertyKey_AllowFrameReordering: false,
                    kVTCompressionPropertyKey_ExpectedFrameRate: Self.rate,
                    // Small text has to stay sharp, and it is a home network.
                    kVTCompressionPropertyKey_AverageBitRate: 24_000_000,
                    kVTCompressionPropertyKey_MaxKeyFrameInterval: 3600
                ] as [CFString: Any] as CFDictionary)
            }
        }
        guard let session else { return done(.failure(.failed)) }
        count += 1
        let code = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: count, timescale: Self.rate),
                                                   duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr else { return done(.failure(.failed)) }
            guard let sample, let format = sample.formatDescription, let data = try? sample.dataBuffer?.dataBytes() else { return done(.failure(.leftOut)) }
            let key = sample.sampleAttachments.first?[.notSync] as? Bool != true
            done(.success(Output(sets: key ? format.parameterSets.map { Data($0) } : [], data: data, key: key)))
        }
        if code != noErr { done(.failure(.failed)) }
    }
}

/// Turns what came back into what a layer shows.
struct AppVideoDecoder {
    private var format: CMVideoFormatDescription?
    private(set) var size = CGSize.zero

    /// A simulator's video does not say that its pictures are in order, so a layer could hold each back for the next.
    /// They are decoded here instead, which gives each at once.
    private var session: VTDecompressionSession?

    mutating func take(_ sets: [Data], simulator: Bool = false) throws {
        let next = try simulator ? CMVideoFormatDescription(h264ParameterSets: sets) : CMVideoFormatDescription(hevcParameterSets: sets)
        if simulator {
            // Each key picture tells the same again.
            if let format, session != nil, CMFormatDescriptionEqual(format, otherFormatDescription: next) { return }
            session = nil
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: next, decoderSpecification: nil, imageBufferAttributes: nil,
                                               outputCallback: nil, decompressionSessionOut: &session) == noErr else { throw CocoaError(.coderInvalidValue) }
        }
        format = next
        size = CGSize(width: Int(next.dimensions.width), height: Int(next.dimensions.height))
    }

    func sample(_ data: Data, key: Bool) throws -> CMSampleBuffer {
        guard let format, !data.isEmpty else { throw CocoaError(.coderValueNotFound) }
        let buffer = try CMBlockBuffer(length: data.count)
        try data.withUnsafeBytes { try buffer.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(dataBuffer: buffer, formatDescription: format, numSamples: 1, sampleTimings: [timing], sampleSizes: [data.count])
        sample.sampleAttachments[0][.displayImmediately] = true
        if !key { sample.sampleAttachments[0][.notSync] = true }
        guard let session else { return sample }
        let shown = OSAllocatedUnfairLock<CMSampleBuffer?>(uncheckedState: nil)
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
            guard let image, let format = try? CMVideoFormatDescription(imageBuffer: image),
                  let made = try? CMSampleBuffer(imageBuffer: image, formatDescription: format, sampleTiming: timing) else { return }
            made.sampleAttachments[0][.displayImmediately] = true
            shown.withLockUnchecked { $0 = made }
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        guard let made = shown.withLockUnchecked({ $0 }) else { throw CocoaError(.coderInvalidValue) }
        return made
    }
}
