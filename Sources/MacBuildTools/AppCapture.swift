import AppKit
import os
import ScreenCaptureKit

/// Live video of the windows of the app a run built, written to this process's output. Never the desktop.
///
/// macOS hands over a picture only when something in those windows changed. No more than a few are on their way at once:
/// while the other Mac has not shown them, newer pictures replace the one that waits, so what it shows is never old.
final class AppCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let away = 3
    /// The longer side, in pixels.
    private static let largest = 2560.0

    // All but the lock is used on this queue alone.
    private let work = DispatchQueue(label: "app-video", qos: .userInteractive)
    private let place = OSAllocatedUnfairLock(initialState: CGRect.null)
    private let folder: String
    private let encoder = AppVideoEncoder()
    private var stream: SCStream?
    /// What the video is of now, and the display it is on.
    private var aimed: (filter: SCContentFilter, display: CGRect)?
    private var windows: [CGWindowID] = []
    private var rect = CGRect.null
    private var changing = false
    private var next = ContinuousClock.now
    private var last: CVPixelBuffer?
    private var waiting = false
    private var unseen = 0
    private var changes = 0
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private let sizes = DispatchQueue(label: "app-size", qos: .utility)
    private var resizable = false
    /// Its own windows, without menus and popovers, and where each window is now.
    private var own: Set<CGWindowID> = []
    private var frames: [CGWindowID: CGRect] = [:]
    private var looking = false
    private var asked = 0
    private var told: AppWindowSize?

    init(folder: String) { self.folder = folder }

    /// Where the picture is on the displays, for clicks on it.
    var area: CGRect { place.withLock { $0 } }

    func start() {
        work.async { [self] in
            send(.hello(input: AppInputPoster.allowed))
            let timer = DispatchSource.makeTimerSource(queue: work)
            timer.schedule(deadline: .now(), repeating: .milliseconds(40), leeway: .milliseconds(5))
            timer.setEventHandler { [self] in
                ticks += 1
                if ticks % 50 == 0 { send(.hello(input: AppInputPoster.allowed)) }
                if ticks % 25 == 1 { look() }
                follow()
                tell()
            }
            timer.resume()
            self.timer = timer
        }
    }

    func shown() {
        work.async { [self] in
            unseen = max(0, unseen - 1)
            if waiting { encode() }
        }
    }

    func restart() {
        work.async { [self] in
            encoder.restart()
            unseen = 0
            encode()
        }
    }

    // MARK: Its size

    /// A size was asked for. What the app made of it is there a moment later.
    func resized(_ number: Int) { work.asyncAfter(deadline: .now() + 0.12) { [self] in asked = max(asked, number) } }

    /// An app that is busy answers late, which may not hold up its pictures.
    private func look() {
        guard !looking else { return }
        looking = true
        sizes.async { [self, folder] in
            let seen = AppInputPoster(folder: folder).look()
            work.async { [self] in
                // One that just moved is not recognized, and is known already.
                own = own.intersection(frames.keys).union(seen.own)
                resizable = seen.resizable
                looking = false
            }
        }
    }

    private func tell() {
        guard !changing, let display = aimed?.display, AppInputPoster.allowed else { return }
        let all = own.compactMap { frames[$0]?.intersection(display) }.filter { !$0.isNull }.reduce(CGRect.null) { $0.union($1) }
        guard !all.isNull, !all.isEmpty else { return }
        let now = AppWindowSize(width: all.width, height: all.height, resizable: resizable, asked: asked)
        guard now != told else { return }
        told = now
        send(.window(now))
    }

    // MARK: The windows

    private func open() -> [(id: CGWindowID, frame: CGRect)] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.width > 1, frame.height > 1, info[kCGWindowAlpha as String] as? Double ?? 1 > 0,
                  AppPicture.inside(AppPicture.executable(pid), folder) else { return nil }
            return (id, frame)
        }
    }

    /// Keeps the video on the app's windows as they open, close, move and change size.
    private func follow() {
        guard !changing, ContinuousClock.now >= next else { return }
        let now = open(), ids = now.map(\.id).sorted()
        if !now.isEmpty { frames = Dictionary(now.map { ($0.id, $0.frame) }) { first, _ in first } }
        let all = now.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        guard ids != windows || all != rect else { return }
        // With no window the last picture stays.
        guard !now.isEmpty else { windows = []; return }
        changing = true
        // The same windows on the same display only moved or changed size.
        let same = ids == windows && stream != nil && aimed?.display.contains(all) == true ? aimed : nil
        Task {
            let changed = if let same { await move(all, same.filter, same.display) } else { await aim(at: ids, frames: now.map(\.frame)) }
            work.async { [self] in
                changing = false
                // One macOS does not list yet, or never does, is not asked for all the time.
                if changed { if windows != ids { look() }; windows = ids; rect = all } else { next = .now + .milliseconds(250) }
            }
        }
    }

    private func move(_ all: CGRect, _ filter: SCContentFilter, _ display: CGRect) async -> Bool {
        guard let stream = work.sync(execute: { stream }) else { return false }
        let part = all.offsetBy(dx: -display.minX, dy: -display.minY).integral
        guard (try? await stream.updateConfiguration(Self.configuration(part, scale: Double(filter.pointPixelScale)))) != nil else { return false }
        place.withLock { $0 = part.offsetBy(dx: display.minX, dy: display.minY) }
        return true
    }

    private func aim(at ids: [CGWindowID], frames: [CGRect]) async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let (index, part) = AppPicture.area(frames, displays: content.displays.map(\.frame)) else { return false }
            let found = content.windows.filter { window in
                ids.contains(window.windowID) && window.owningApplication.map { AppPicture.inside(AppPicture.executable($0.processID), folder) } == true
            }
            guard !found.isEmpty else { return false }
            let filter = SCContentFilter(display: content.displays[index], including: found)
            let config = Self.configuration(part, scale: Double(filter.pointPixelScale))
            let (stream, started) = work.sync { () -> (SCStream, Bool) in
                if let stream = self.stream { return (stream, true) }
                return (SCStream(filter: filter, configuration: config, delegate: self), false)
            }
            if started {
                try await stream.updateContentFilter(filter)
                try await stream.updateConfiguration(config)
            } else {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: work)
                try await stream.startCapture()
                work.sync { self.stream = stream }
            }
            let display = content.displays[index].frame
            place.withLock { $0 = part.offsetBy(dx: display.minX, dy: display.minY) }
            work.sync { aimed = (filter, display) }
            return found.count == ids.count
        } catch { return false }
    }

    static func configuration(_ part: CGRect, scale: Double) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = min(scale, largest / max(part.width, part.height))
        config.sourceRect = part
        // The encoder takes even sizes alone.
        config.width = max(64, Int(part.width * scale) & ~1)
        config.height = max(64, Int(part.height * scale) & ~1)
        config.minimumFrameInterval = CMTime(value: 1, timescale: AppVideoEncoder.rate)
        config.queueDepth = 6
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        config.backgroundColor = .black
        return config
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        // A display that came or went, for one. The next look starts another.
        work.async { [self] in self.stream = nil; windows = []; rect = .null }
    }

    // MARK: The pictures

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sample.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue else { return }
        last = buffer
        changes += 1
        encode()
        sharpen(changes, after: 0.12)
    }

    /// A picture made in a hurry is soft. Once nothing moves it is made again, which costs little and brings back the detail.
    private func sharpen(_ change: Int, after delay: Double) {
        work.asyncAfter(deadline: .now() + delay) { [self] in
            guard change == changes else { return }
            encode()
            if delay < 0.3 { sharpen(change, after: 0.3) }
        }
    }

    private func encode() {
        guard let last else { return }
        guard unseen < Self.away else { waiting = true; return }
        waiting = false
        unseen += 1
        encoder.encode(last) { [self] result in
            work.async { [self] in
                switch result {
                case .success(let output):
                    if output.key { send(.format(output.sets)) }
                    send(.picture(output.data, key: output.key))
                case .failure(let problem):
                    if problem == .failed { encoder.restart() }
                    unseen = max(0, unseen - 1)
                    let change = changes
                    work.asyncAfter(deadline: .now() + (problem == .failed ? 0.3 : 0.03)) { [self] in if change == changes { encode() } }
                }
            }
        }
    }

    private func send(_ packet: AppVideoPacket) { packet.write() }
}
