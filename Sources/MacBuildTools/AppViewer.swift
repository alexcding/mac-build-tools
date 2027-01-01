import AVFoundation
import SwiftUI

/// What the live video takes, measured here each second.
@MainActor final class AppVideoStats: ObservableObject {
    @Published private(set) var pictures = 0
    @Published private(set) var bytes = 0
    /// From a click or key to the next picture, in seconds.
    @Published private(set) var delay: Double?

    private var count = 0, size = 0
    private var last = Date.distantPast
    private var asked: Date?
    private var delays: [Double] = []

    func picture(_ bytes: Int, at now: Date = Date()) {
        count += 1
        size += bytes
        last = now
        guard let began = asked else { return }
        asked = nil
        let took = now.timeIntervalSince(began)
        if took < 1 { delays = (delays + [took]).suffix(5) }
    }

    /// Only when the picture stood still, or the next one could be something else's.
    func input(at now: Date = Date()) {
        if now.timeIntervalSince(last) > 0.15, asked.map({ now.timeIntervalSince($0) > 1 }) ?? true { asked = now }
    }

    func second() {
        if pictures != count { pictures = count }
        if bytes != size { bytes = size }
        let middle = delays.isEmpty ? nil : delays.sorted()[delays.count / 2]
        if delay != middle { delay = middle }
        count = 0
        size = 0
    }

    func clear() {
        delays = []
        asked = nil
        last = .distantPast
        count = 0
        size = 0
        second()
    }
}

/// Shows an app open on another Mac, and sends back what is clicked and typed on it. It asks again by itself when the line breaks.
@MainActor final class AppViewer: ObservableObject {
    /// In pixels. Nothing until the first picture.
    @Published private(set) var size: CGSize?
    @Published private(set) var takesInput = false
    /// A Mac app's windows, once the other Mac tells of them.
    @Published private(set) var window: AppWindowSize?
    private var asked = 0
    @Published private(set) var problem = ""
    let layer = AVSampleBufferDisplayLayer()
    let stats = AppVideoStats()

    private var ticking: Task<Void, Never>?
    private var process: Process?
    /// What brings the video, for a test without another Mac.
    var command: [String]?
    private var input: FileHandle?
    private var decoder = AppVideoDecoder()
    private var lost = false
    private var round = 0
    @Published var turned = false { didSet { measure() } }
    /// A picture that was asked for, upright as it is shown.
    var took: (NSImage) -> Void = { _ in }
    /// This connection has brought a picture.
    private var shown = false
    private var target: (host: String, run: String)?

    init() {
        layer.videoGravity = .resizeAspect
        layer.preventsDisplaySleepDuringVideoPlayback = false
    }

    func start(host: String, run: String) {
        guard target == nil else { return }
        target = (host, run)
        ticking = Task { [stats] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                stats.second()
            }
        }
        connect()
    }

    func stop() {
        target = nil
        ticking?.cancel()
        ticking = nil
        stats.clear()
        // The last picture would be an old one when it is shown again.
        shown = false
        turned = false
        took = { _ in }
        size = nil
        window = nil
        asked = 0
        lost = false
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        round += 1
        try? input?.close()
        input = nil
        process?.terminate()
        process = nil
        takesInput = false
    }

    private func connect() {
        guard let target else { return }
        round += 1
        let round = round, process = Process(), control = Pipe(), video = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.standardInput = control
        process.standardOutput = video
        process.standardError = errors
        do {
            if let command {
                process.executableURL = URL(fileURLWithPath: command[0])
                process.arguments = Array(command.dropFirst())
            } else { process.arguments = ["-IB", try RunnerDiscovery.script().path, "_view", target.host, target.run] }
            try process.run()
        } catch { problem = error.localizedDescription; return }
        self.process = process
        input = control.fileHandleForWriting
        _ = fcntl(control.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // A network that hangs never holds this app up. What does not fit is dropped.
        _ = fcntl(control.fileHandleForWriting.fileDescriptor, F_SETFL, O_NONBLOCK)
        // The video is large and may not wait behind this app's other work.
        Thread.detachNewThread { [weak self] in
            var reader = AppVideoPacket.Reader()
            while case let data = video.fileHandleForReading.availableData, !data.isEmpty, let packets = try? reader.read(data) {
                if !packets.isEmpty { DispatchQueue.main.async { MainActor.assumeIsolated { self?.take(packets, round) } } }
            }
            process.terminate()
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(text, round) } }
        }
    }

    private func take(_ packets: [AppVideoPacket], _ round: Int) {
        guard round == self.round else { return }
        for packet in packets {
            switch packet {
            case .hello(let input):
                if takesInput != input { takesInput = input }
                if !problem.isEmpty { problem = "" }
            case .format(let sets):
                do { try decoder.take(sets) } catch { lose() }
            case .simulator(let sets):
                do { try decoder.take(sets, simulator: true) } catch { lose() }
            case .window(let now):
                // One from before the last size asked for is already old.
                if now.asked >= asked, window != now { window = now }
            case .turned(let now): if turned != now { turned = now }
            case .screenshot(let png):
                if let image = Self.turn(png, turned) { took(image) }
            case .picture(let data, let key):
                if key { lost = false }
                stats.picture(data.count)
                shown = true
                show(data, key)
                send(AppInput(kind: .shown))
            }
        }
    }

    private func show(_ data: Data, _ key: Bool) {
        let renderer = layer.sampleBufferRenderer
        // macOS lets go of its decoder now and then, as after sleep.
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            if !key { return lose() }
        }
        guard !lost, let sample = try? decoder.sample(data, key: key) else { return lose() }
        renderer.enqueue(sample)
        measure()
    }

    private func measure() {
        guard shown else { return }
        let next = turned ? CGSize(width: decoder.size.height, height: decoder.size.width) : decoder.size
        if size != next { size = next }
    }

    static func turn(_ png: Data, _ turned: Bool) -> NSImage? {
        guard let image = NSBitmapImageRep(data: png)?.cgImage else { return nil }
        let size = CGSize(width: image.width, height: image.height), shown = turned ? CGSize(width: size.height, height: size.width) : size
        guard turned else { return NSImage(cgImage: image, size: size) }
        guard let context = CGContext(data: nil, width: Int(shown.width), height: Int(shown.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: shown.width, y: 0)
        context.rotate(by: .pi / 2)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return context.makeImage().map { NSImage(cgImage: $0, size: shown) }
    }

    /// Where something on a device that lies on its left side is on its own upright screen.
    nonisolated static func upright(_ event: AppInput) -> AppInput {
        var event = event
        (event.x, event.y) = (1 - event.y, event.x)
        (event.dx, event.dy) = (-event.dy, event.dx)
        return event
    }

    private func lose() {
        guard !lost else { return }
        lost = true
        send(AppInput(kind: .fresh))
    }

    private func ended(_ text: String, _ round: Int) {
        guard round == self.round, target != nil else { return }
        let shown = self.shown
        self.shown = false
        takesInput = false
        // The next connection counts anew.
        asked = 0
        input = nil
        process = nil
        problem = String(text.replacingOccurrences(of: "Mac Build Tools runner failed. ", with: "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        Task {
            // One that was up is most often back at once.
            try? await Task.sleep(for: shown ? .milliseconds(200) : .seconds(1))
            if round == self.round { connect() }
        }
    }

    func resize(_ size: CGSize) {
        guard input != nil else { return }
        asked += 1
        send(AppInput(kind: .size, x: size.width, y: size.height, key: asked))
    }

    func send(_ event: AppInput) {
        if event.kind == .down || event.kind == .keyDown { stats.input() }
        guard let input, var line = try? JSONEncoder().encode(turned ? Self.upright(event) : event) else { return }
        line.append(10)
        _ = line.withUnsafeBytes { write(input.fileDescriptor, $0.baseAddress, $0.count) }
    }
}

/// The video itself.
struct AppVideoView: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    var turned = false

    func makeNSView(context: Context) -> Surface { Surface(layer) }
    func updateNSView(_ view: Surface, context: Context) {
        if view.turned != turned { view.turned = turned; view.needsLayout = true }
    }

    final class Surface: NSView {
        private let video: AVSampleBufferDisplayLayer
        var turned = false
        override var mouseDownCanMoveWindow: Bool { false }
        init(_ video: AVSampleBufferDisplayLayer) {
            self.video = video
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(video)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.bounds = CGRect(origin: .zero, size: turned ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
            video.position = CGPoint(x: bounds.midX, y: bounds.midY)
            video.setAffineTransform(turned ? CGAffineTransform(rotationAngle: .pi / 2) : .identity)
            CATransaction.commit()
        }
    }
}
