import AVFoundation
import CoreMedia
import os
import VideoToolbox

/// What goes between two Macs while one shows an app open on the other: a length, a kind and its bytes.
enum AppVideoPacket: Equatable, Sendable {
    /// Said at first and now and then, so silence means the other Mac is gone. Whether it takes clicks and keys.
    case hello(input: Bool)
    /// What a decoder has to know before the first picture.
    case format([Data])
    /// key: one that needs none before it.
    case picture(Data, key: Bool)

    static let limit = 16 << 20

    var bytes: Data {
        var body = Data()
        switch self {
        case .hello(let input): body += [1, input ? 1 : 0]
        case .format(let sets):
            body.append(2)
            for set in sets { body += Self.length(set.count) + set }
        case .picture(let data, let key):
            body.append(key ? 3 : 4)
            body += data
        }
        return Self.length(body.count) + body
    }

    private static func length(_ count: Int) -> Data { withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) } }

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
            case 2:
                var sets: [Data] = []
                while !rest.isEmpty {
                    guard let count = count(Data(rest)), count > 0, rest.count >= 4 + count else { throw CocoaError(.coderReadCorrupt) }
                    sets.append(Data(rest.dropFirst(4).prefix(count)))
                    rest = rest.dropFirst(4 + count)
                }
                return .format(sets)
            case 3, 4: return .picture(Data(rest), key: body[0] == 3)
            // A later version's.
            default: return nil
            }
        }
    }
}

/// Apple's hardware HEVC in the mode made for calls: each picture comes out at once and needs only those before it.
final class AppVideoEncoder {
    struct Output: Sendable { let sets: [Data], data: Data, key: Bool }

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

    /// done is told nil for one the encoder left out to keep to its share, or could not make.
    func encode(_ buffer: CVPixelBuffer, done: @escaping @Sendable (Output?) -> Void) {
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
        guard let session else { return done(nil) }
        count += 1
        let code = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: count, timescale: Self.rate),
                                                   duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let format = sample.formatDescription, let data = try? sample.dataBuffer?.dataBytes() else { return done(nil) }
            let key = sample.sampleAttachments.first?[.notSync] as? Bool != true
            done(Output(sets: key ? format.parameterSets.map { Data($0) } : [], data: data, key: key))
        }
        if code != noErr { done(nil) }
    }
}

/// Turns what came back into what a layer shows.
struct AppVideoDecoder {
    private var format: CMVideoFormatDescription?
    private(set) var size = CGSize.zero

    mutating func take(_ sets: [Data]) throws {
        let next = try CMVideoFormatDescription(hevcParameterSets: sets)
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
        return sample
    }
}
