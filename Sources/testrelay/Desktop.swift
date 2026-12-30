import CoreGraphics
import Darwin
import Foundation

struct Job: Codable {
    let arguments: [String]
    let collectResults: Bool
    var previewID: UUID? = nil
}

func backgroundLogin() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return (session["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == getuid()
        && session["kCGSessionLoginDoneKey"] as? Bool == true
        && session["kCGSSessionOnConsoleKey"] as? Bool == false
}

func connectWorker(_ name: String, timeout: Int? = nil, onReady: (Bool) -> Void = { _ in }) throws -> Channel {
    let uid = try userID(name)
    guard uid != getuid() else { throw Failure("Refusing to use your own login for UI automation.") }
    let peer = try Channel()
    if let timeout { peer.limitWait(seconds: timeout) }
    try peer.connectTo(uid)
    let (type, flags) = try peer.receive()
    guard type == .ready else { throw Failure("Unexpected worker response.") }
    onReady(flags.first == 1)
    return peer
}

func submit(_ request: Job, to peer: Channel, user: String, results: URL?) throws -> Int32 {
    let kind: Activity.Kind = request.collectResults
        ? (request.arguments.contains(where: { $0.hasPrefix("platform=iOS Simulator") }) ? .ios : .mac)
        : .desktop
    let activity = Activity(kind: kind, worker: user)
    var job = request
    job.previewID = activity.id
    return try Workspace.withTemporaryRoot { workspace in
        let preparation = workspace.preparation
        let descriptor = peer.fd
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, { _ in })
            let listener = DispatchSource.makeSignalSource(signal: number, queue: .global())
            listener.setEventHandler {
                preparation.cancel()
                shutdown(descriptor, SHUT_RDWR)
            }
            listener.resume()
            return listener
        }
        defer { signals.forEach { $0.cancel() } }
        try workspace.snapshot()
        let archiveURL = workspace.root.appendingPathComponent("source.tar")
        try archive(workspace.project, to: archiveURL)
        try peer.send(.job, JSONEncoder().encode(job))
        try peer.sendFile(archiveURL)
        let card = activity.publish()
        defer { if let card { try? FileManager.default.removeItem(at: card) } }
        var received = false
        while true {
            let (type, data) = try peer.receive()
            switch type {
            case .log: try FileHandle.standardOutput.write(contentsOf: data)
            case .results:
                guard let results, !received else { throw Failure("Unexpected results.") }
                let bundle = workspace.root.appendingPathComponent("results.tar")
                try peer.receiveFile(bundle)
                try unpack(bundle, to: results)
                received = true
                report("Saved \(results.path)")
            case .done:
                guard let code = Int32(String(decoding: data, as: UTF8.self)) else { throw Failure("Invalid status.") }
                if results != nil && !received && code == 0 { throw Failure("Xcode returned no result bundle.") }
                return code
            default: throw Failure("Unknown worker response.")
            }
        }
    }
}

func serve(owner: String, previews: Bool) throws {
    let caller = try userID(owner)
    guard caller != getuid(), getuid() >= 501 else {
        throw Failure("Start the worker in a separate standard test account. Specify your normal account after --allow.")
    }
    let listener = try Channel()
    try listener.listenForJobs()
    report("Worker ready for \(owner). Switch back to that account without logging out. Keep this process running.")
    let shutdownRequest = Progress(totalUnitCount: -1)
    let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
        signal(number, { _ in })
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { shutdownRequest.cancel() }
        source.resume()
        return source
    }
    defer {
        signals.forEach { $0.cancel() }
        unlink(endpoint(getuid()))
    }
    while !shutdownRequest.isCancelled {
        var pending = pollfd(fd: listener.fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pending, 1, 200)
        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
        guard ready > 0 else { throw systemFailure("Waiting for connection") }
        let fd = accept(listener.fd, nil, nil)
        if fd < 0 && errno == EINTR { continue }
        let peer = try Channel(fd)
        do {
            try peer.authenticate(caller)
            // Unblock a stalled transfer if the worker stops.
            let watch = DispatchSource.makeTimerSource(queue: .global())
            watch.schedule(deadline: .now(), repeating: .milliseconds(200))
            watch.setEventHandler { if shutdownRequest.isCancelled { shutdown(fd, SHUT_RDWR) } }
            watch.resume()
            defer { watch.cancel() }
            try handleJob(peer, viewer: caller, previews: previews) { !shutdownRequest.isCancelled && backgroundLogin() }
        } catch {
            try? peer.send(.error, Data(String(describing: error).utf8))
        }
    }
}

func handleJob(_ peer: Channel, viewer: uid_t? = nil, previews: Bool = false, permitted: () -> Bool) throws {
    guard permitted() else { throw Failure("The worker needs a logged-in background desktop. Switch back to your main account.") }
    try peer.send(.ready, Data([previews ? 1 : 0]))
    let (kind, data) = try peer.receive()
    if kind == .checkPreview {
        guard previews else { throw Failure("Enable desktop previews in the worker account and restart the worker.") }
        guard let viewer, viewer != getuid(), permitted() else { throw Failure("A second login is required.") }
        let id = try JSONDecoder().decode(UUID.self, from: data)
        guard let server = PreviewServer.start(id: id, viewer: viewer, enabled: true) else {
            throw Failure("Could not start a preview connection.")
        }
        defer { server.stopServing() }
        try peer.send(.ready)
        let deadline = ContinuousClock.now + .seconds(6)
        while .now < deadline, permitted(), !peer.disconnected {
            server.acceptIfRequested()
            usleep(30_000)
        }
        return
    }
    guard kind == .job else { throw Failure("Expected a job.") }
    let job = try JSONDecoder().decode(Job.self, from: data)
    guard !job.arguments.isEmpty else { throw Failure("Missing command.") }
    let code = try Workspace.withTemporaryRoot { workspace in
        let input = workspace.root.appendingPathComponent("source.tar")
        try peer.receiveFile(input)
        try unpack(input, to: workspace.project)
        try FileManager.default.removeItem(at: input)
        let child = Process()
        try workspace.configure(child)
        // Worker tools live in this account. Never forward the client's
        // environment, developer credentials or paths to its private home.
        let userHome = FileManager.default.homeDirectoryForCurrentUser.path
        let path = "\(userHome)/.cargo/bin:\(userHome)/.bun/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        child.environment?["PATH"] = path
        child.environment?["RUSTUP_HOME"] = "\(userHome)/.rustup"
        let result = workspace.root.appendingPathComponent("Tests.xcresult")
        var args = job.arguments
        if job.collectResults {
            args += ["-derivedDataPath", workspace.root.appendingPathComponent("DerivedData").path,
                     "-resultBundlePath", result.path, "test"]
        }
        child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        child.arguments = ["--"] + args
        child.standardInput = FileHandle.nullDevice
        let preview = PreviewServer.start(id: job.previewID, viewer: viewer, enabled: previews)
        let code = try stream(child, to: peer, preview: preview, permitted: permitted)
        if job.collectResults, FileManager.default.fileExists(atPath: result.path) {
            let file = workspace.root.appendingPathComponent("results.tar")
            try archive(result, to: file)
            try peer.send(.results)
            try peer.sendFile(file)
        }
        return code
    }
    try peer.send(.done, Data(String(code).utf8))
}

private func stream(_ child: Process, to peer: Channel, preview: PreviewServer?, permitted: () -> Bool) throws -> Int32 {
    defer { preview?.stopServing() }
    let output = Pipe()
    child.standardOutput = output
    child.standardError = output
    let fd = output.fileHandleForReading.fileDescriptor
    guard permitted(), !peer.disconnected else { throw Failure("Background desktop unavailable. Job cancelled.") }
    try child.run()
    defer {
        if child.isRunning {
            stop(child)
            for _ in 0..<20 where child.isRunning { usleep(50_000) }
            stop(child, signal: SIGKILL)
        }
        child.waitUntilExit()
    }
    var buffer = [UInt8](repeating: 0, count: 65536)
    var eof = false
    while true {
        guard permitted(), !peer.disconnected else { throw Failure("Lost the background desktop or client. Job cancelled.") }
        preview?.acceptIfRequested()
        if eof {
            if !child.isRunning { break }
            usleep(100_000)
            continue
        }
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&event, 1, 150)
        if ready < 0 && errno == EINTR { continue }
        guard ready >= 0 else { throw systemFailure("Reading command log") }
        if ready == 0 {
            if !child.isRunning { break }
            continue
        }
        let count = read(fd, &buffer, buffer.count)
        if count < 0 && errno == EINTR { continue }
        guard count >= 0 else { throw systemFailure("Reading command log") }
        if count == 0 { eof = true }
        else { try peer.send(.log, Data(buffer.prefix(count))) }
    }
    return status(child)
}
