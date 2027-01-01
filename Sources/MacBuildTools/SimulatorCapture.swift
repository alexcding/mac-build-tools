import AppKit
import Foundation

/// A simulator's screen as live video on this process's output, and the clicks and keys on its input as touches there.
///
/// The screen is read by Synara's device helper (Scripts/device-helper), which needs neither the Simulator app nor this Mac's screen.
final class SimulatorCapture: @unchecked Sendable {
    private static let away = 8

    // All of it is used on this queue alone, but for the reading of the helper's own pipes.
    private let work = DispatchQueue(label: "simulator-video", qos: .userInteractive)
    private let helper = Process()
    private let control = Pipe(), replies = Pipe()
    private let device: String
    private let folder: String
    private var count = 0
    private var unseen = 0
    private var skipping = false
    private var timer: DispatchSourceTimer?
    private var size = CGSize(width: 400, height: 850)
    private var touch: CGPoint?
    private var finger: (at: CGPoint, moves: Int)?

    private var turned = false, turning = false

    private static let attach = 1, stream = 2, picture = 3

    init(helper: String, device: String) throws {
        self.device = device
        // A socket's path has to be short.
        var template = Array("/tmp/mbt-sim.XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw Failure("No folder for the simulator’s video.") }
        folder = String(cString: made)
        self.helper.executableURL = URL(fileURLWithPath: helper)
        self.helper.standardInput = control
        self.helper.standardOutput = replies
        self.helper.standardError = FileHandle.nullDevice
    }

    /// `_sim-live HELPER DEVICE`, until its input closes.
    static func live(_ arguments: [String]) -> Never {
        guard arguments.count == 2, let capture = try? SimulatorCapture(helper: arguments[0], device: arguments[1]) else { exit(2) }
        signal(SIGPIPE, SIG_IGN)
        do { try capture.start() } catch { report(String(describing: error)); capture.end(1) }
        Thread.detachNewThread {
            let decoder = JSONDecoder()
            while let line = readLine() {
                if let input = try? decoder.decode(AppInput.self, from: Data(line.utf8)) { capture.work.async { capture.take(input) } }
            }
            capture.work.async {
                capture.lift()
                capture.end(0)
            }
        }
        dispatchMain()
    }

    private func end(_ code: Int32) -> Never {
        // It lets go of the simulator when its input closes.
        try? control.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(2)
        while helper.isRunning, Date() < deadline { usleep(20_000) }
        if helper.isRunning { helper.terminate() }
        try? FileManager.default.removeItem(atPath: folder)
        exit(code)
    }

    private func start() throws {
        let path = folder + "/video", listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard listener >= 0, bound == 0, listen(listener, 1) == 0 else { throw Failure("No way to the simulator’s video.") }
        try helper.run()
        _ = fcntl(control.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        Thread.detachNewThread { [self] in
            var pending = Data()
            while case let data = replies.fileHandleForReading.availableData, !data.isEmpty {
                pending.append(data)
                while let end = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<end])
                    pending = Data(pending[(end + 1)...])
                    work.async { [self] in answered(line) }
                }
            }
            work.async { [self] in end(1) }
        }
        Thread.detachNewThread { [self] in
            let video = accept(listener, nil, nil)
            guard video >= 0 else { return }
            let file = FileHandle(fileDescriptor: video)
            while let head = try? file.read(upToCount: 4), head.count == 4 {
                let size = head.reversed().reduce(0) { $0 << 8 | Int($1) }
                guard size <= AppVideoPacket.limit, let record = try? file.read(upToCount: size), record.count == size else { break }
                work.async { [self] in show(record) }
            }
        }
        work.async { [self] in
            ask("attach", ["udid": device], id: Self.attach)
            AppVideoPacket.hello(input: true).write()
            let timer = DispatchSource.makeTimerSource(queue: work)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { AppVideoPacket.hello(input: true).write() }
            timer.resume()
            self.timer = timer
            // Someone may have turned it before.
            orientation(["get", "--device", device]) { [self] text in
                if text?.contains("landscape") == true { turned = true; AppVideoPacket.turned(true).write() }
            }
        }
    }

    private func ask(_ method: String, _ params: [String: Any] = [:], id: Int? = nil) {
        count += 1
        guard var line = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id ?? count + 100, "method": method, "params": params]) else { return }
        line.append(10)
        try? control.fileHandleForWriting.write(contentsOf: line)
    }

    /// Xcode's own command turns it. What it says comes back on the queue, or nothing when it could not.
    private func orientation(_ arguments: [String], done: @escaping @Sendable (String?) -> Void) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["devicectl", "device", "orientation"] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        Thread.detachNewThread { [work] in
            var text: String?
            if (try? process.run()) != nil {
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 { text = String(decoding: data, as: UTF8.self) }
            }
            work.async { done(text) }
        }
    }

    private func answered(_ line: Data) {
        guard let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = reply["id"] as? Int else { return }
        if let error = reply["error"] as? [String: Any], id == Self.attach || id == Self.stream {
            report("The simulator’s screen cannot be shown. \(error["message"] as? String ?? "")")
            end(1)
        }
        if id == Self.picture {
            let file = URL(fileURLWithPath: folder + "/picture.png")
            if let png = try? Data(contentsOf: file), !png.isEmpty, png.count < AppVideoPacket.limit { AppVideoPacket.screenshot(png).write() }
            try? FileManager.default.removeItem(at: file)
        }
        if id == Self.attach { ask("stream.start", ["socketPath": folder + "/video", "maxDimension": 1600], id: Self.stream) }
        if id == Self.stream, let result = reply["result"] as? [String: Any], let width = result["pixelWidth"] as? Int, let height = result["pixelHeight"] as? Int, width > 0, height > 0 {
            // About a phone's or an iPad's size in points, for how far a scroll goes.
            let scale = (width > height ? Double(width) / Double(height) : Double(height) / Double(width)) > 1.7 ? 850.0 : 1200
            size = CGSize(width: Double(width) * scale / Double(max(width, height)), height: Double(height) * scale / Double(max(width, height)))
        }
    }

    // MARK: The pictures

    private func show(_ record: Data) {
        guard let (key, units) = Self.units(record) else { return }
        let sets = units.filter { [7, 8].contains($0[0] & 0x1F) }, rest = units.filter { ![7, 8].contains($0[0] & 0x1F) }
        if sets.count > 1 { AppVideoPacket.simulator(sets).write() }
        guard !rest.isEmpty else { return }
        // A slow line gets fewer pictures, never old ones. After a gap only one that needs none before it can be shown.
        if key, unseen < Self.away { skipping = false }
        if unseen >= Self.away { skipping = true }
        guard !skipping else { return }
        unseen += 1
        AppVideoPacket.picture(rest.reduce(into: Data()) { $0 += AppVideoPacket.length($1.count) + $1 }, key: key).write()
    }

    /// A record of the helper's: a small header, then H.264 between start codes.
    static func units(_ record: Data) -> (key: Bool, units: [Data])? {
        let bytes = [UInt8](record)
        guard bytes.count > 17, bytes[0] == 0x46, bytes[1] == 0x53, bytes[2] == 1, bytes.count > 17 + Int(bytes[16]) else { return nil }
        var units: [Data] = [], began: Int?, at = 17 + Int(bytes[16])
        func add(_ end: Int) {
            guard let began else { return }
            var end = end
            while end > began, bytes[end - 1] == 0 { end -= 1 }
            if end > began { units.append(Data(bytes[began..<end])) }
        }
        while at + 2 < bytes.count {
            if bytes[at + 2] > 1 { at += 3 }
            else if bytes[at] == 0, bytes[at + 1] == 0, bytes[at + 2] == 1 { add(at); at += 3; began = at }
            else { at += 1 }
        }
        add(bytes.count)
        return (bytes[3] & 1 != 0, units)
    }

    // MARK: Touches and keys

    private func take(_ input: AppInput) {
        let at = CGPoint(x: min(1, max(0, input.x)), y: min(1, max(0, input.y)))
        switch input.kind {
        case .shown:
            unseen = max(0, unseen - 1)
            if skipping, unseen == 0 { ask("stream.keyframe") }
        case .fresh:
            unseen = 0
            ask("stream.keyframe")
        case .down where input.button == 0:
            lift()
            touch = at
            send("down", at)
        case .drag where touch != nil:
            touch = at
            send("move", at)
        case .up where touch != nil:
            touch = nil
            send("up", at)
        case .scroll: scroll(at, input)
        case .keyDown: key(input)
        case .release: lift()
        case .screenshot: ask("screenshot", ["path": folder + "/picture.png"], id: Self.picture)
        case .press where ["lock", "volume-up", "volume-down"].contains(input.text): ask("button", ["name": input.text])
        case .turn where !turning:
            lift()
            turning = true
            orientation(["set", "--device", device, turned ? "portrait" : "landscapeLeft"]) { [self] text in
                turning = false
                guard text != nil else { return }
                turned.toggle()
                AppVideoPacket.turned(turned).write()
            }
        default: break
        }
    }

    private func send(_ phase: String, _ at: CGPoint) { ask("touch", ["phase": phase, "x": at.x, "y": at.y]) }

    private func lift() {
        if let touch { send("up", touch) }
        if let finger { send("up", finger.at) }
        touch = nil
        finger = nil
    }

    /// A finger put down where the pointer is, and moved as far as the scroll goes.
    private func scroll(_ at: CGPoint, _ input: AppInput) {
        guard touch == nil, abs(input.dx) < 10_000, abs(input.dy) < 10_000 else { return }
        // Its edges are the system's.
        let inside = 0.06...0.94
        func held(_ value: Double) -> Double { min(inside.upperBound, max(inside.lowerBound, value)) }
        if finger == nil {
            let start = CGPoint(x: held(at.x), y: held(at.y))
            send("down", start)
            finger = (start, 0)
        }
        guard var now = finger else { return }
        let next = CGPoint(x: now.at.x + input.dx / size.width, y: now.at.y + input.dy / size.height)
        now = (CGPoint(x: held(next.x), y: held(next.y)), now.moves + 1)
        send("move", now.at)
        finger = now
        if now.at != next {
            // At the edge it is put down again, as a person does.
            send("up", now.at)
            finger = nil
            return
        }
        let moves = now.moves
        work.asyncAfter(deadline: .now() + 0.12) { [self] in
            if let finger, finger.moves == moves { send("up", finger.at); self.finger = nil }
        }
    }

    private func key(_ input: AppInput) {
        let flags = NSEvent.ModifierFlags(rawValue: input.flags)
        // As in Simulator.
        if flags.contains([.command, .shift]), input.key == 4 { return ask("button", ["name": "home"]) }
        let plain = flags.isDisjoint(with: [.command, .control])
        if plain, !input.text.isEmpty, input.text.unicodeScalars.allSatisfy({ (32..<127).contains($0.value) }) { return ask("text", ["text": input.text]) }
        guard let usage = Self.usages[input.key] else { return }
        let held = [(NSEvent.ModifierFlags.control, 224), (.shift, 225), (.option, 226), (.command, 227)].filter { flags.contains($0.0) }.map(\.1)
        for usage in held { ask("key", ["usage": usage, "phase": "down"]) }
        ask("key", ["usage": usage])
        for usage in held.reversed() { ask("key", ["usage": usage, "phase": "up"]) }
    }

    /// A Mac's key codes as a USB keyboard's.
    static let usages: [Int: Int] = [
        0: 4, 11: 5, 8: 6, 2: 7, 14: 8, 3: 9, 5: 10, 4: 11, 34: 12, 38: 13, 40: 14, 37: 15, 46: 16, 45: 17, 31: 18, 35: 19, 12: 20, 15: 21, 1: 22,
        17: 23, 32: 24, 9: 25, 13: 26, 7: 27, 16: 28, 6: 29, 18: 30, 19: 31, 20: 32, 21: 33, 23: 34, 22: 35, 26: 36, 28: 37, 25: 38, 29: 39,
        36: 40, 76: 40, 53: 41, 51: 42, 48: 43, 49: 44, 27: 45, 24: 46, 33: 47, 30: 48, 42: 49, 41: 51, 39: 52, 50: 53, 43: 54, 47: 55, 44: 56,
        115: 74, 116: 75, 117: 76, 119: 77, 121: 78, 124: 79, 123: 80, 125: 81, 126: 82
    ]
}
