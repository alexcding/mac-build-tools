import AVFoundation
import SwiftUI

/// Shows an app open on another Mac, and sends back what is clicked and typed on it. It asks again by itself when the line breaks.
@MainActor final class AppViewer: ObservableObject {
    /// In pixels. Nothing until the first picture.
    @Published private(set) var size: CGSize?
    @Published private(set) var takesInput = false
    @Published private(set) var problem = ""
    let layer = AVSampleBufferDisplayLayer()

    private var process: Process?
    private var input: FileHandle?
    private var decoder = AppVideoDecoder()
    private var lost = false
    private var round = 0
    private var target: (host: String, run: String)?

    init() {
        layer.videoGravity = .resizeAspect
        layer.preventsDisplaySleepDuringVideoPlayback = false
    }

    func start(host: String, run: String) {
        guard target == nil else { return }
        target = (host, run)
        connect()
    }

    func stop() {
        target = nil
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
            process.arguments = ["-IB", try RunnerDiscovery.script().path, "_view", target.host, target.run]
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
            case .picture(let data, let key):
                if key { lost = false }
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
        if size != decoder.size { size = decoder.size }
    }

    private func lose() {
        guard !lost else { return }
        lost = true
        send(AppInput(kind: .fresh))
    }

    private func ended(_ text: String, _ round: Int) {
        guard round == self.round, target != nil else { return }
        takesInput = false
        input = nil
        process = nil
        problem = String(text.replacingOccurrences(of: "Mac Build Tools runner failed. ", with: "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        Task {
            try? await Task.sleep(for: .seconds(1))
            if round == self.round { connect() }
        }
    }

    func send(_ event: AppInput) {
        guard let input, var line = try? JSONEncoder().encode(event) else { return }
        line.append(10)
        _ = line.withUnsafeBytes { write(input.fileDescriptor, $0.baseAddress, $0.count) }
    }
}

/// The video itself.
struct AppVideoView: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> Surface { Surface(layer) }
    func updateNSView(_ view: Surface, context: Context) {}

    final class Surface: NSView {
        private let video: AVSampleBufferDisplayLayer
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
            video.frame = bounds
            CATransaction.commit()
        }
    }
}
