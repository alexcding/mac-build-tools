import Darwin
import Foundation
import Testing
@testable import testrelay

@Test func refusesActiveUser() {
    #expect(throws: Failure.self) { try connectWorker(NSUserName()) }
}

@Test func validatesXcodeOptions() throws {
    let base = ["--project", "Demo.xcodeproj", "--scheme", "Demo"]
    let mac = try TestRequest(base + ["--plan", "UI"])
    #expect(mac.job.arguments.contains("platform=macOS"))
    #expect(mac.job.arguments.contains("UI"))
    #expect(mac.results.pathExtension == "xcresult")
    let ios = try TestRequest(base + ["--ios", "iPhone 18 Pro"])
    #expect(ios.job.arguments.contains("platform=iOS Simulator,name=iPhone 18 Pro"))
    #expect(ios.job.arguments.contains("-parallel-testing-worker-count"))
    #expect(throws: Failure.self) { try TestRequest(base + ["--ios", "iPhone,id=bad"]) }
    #expect(throws: Failure.self) { try TestRequest(["--scheme", "A", "--project", "../A.xcodeproj"]) }
    #expect(throws: Failure.self) { try TestRequest(base + ["--unknown"]) }
}

private func pair() throws -> (Channel, Channel) {
    var sockets = [Int32](repeating: -1, count: 2)
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw systemFailure("socketpair") }
    return (try Channel(sockets[0]), try Channel(sockets[1]))
}

@Test func rejectsForegroundBeforeTransfer() throws {
    let (_, server) = try pair()
    #expect(throws: Failure.self) { try handleJob(server, permitted: { false }) }
}

@Test func roundTrip() throws {
    try Workspace.withTemporaryRoot { tmp in
        let (client, server) = try pair()
        let fd = dup(server.fd)
        let worker = DispatchGroup()
        worker.enter()
        DispatchQueue.global().async {
            defer { worker.leave() }
            do {
                let peer = try Channel(fd)
                try handleJob(peer, permitted: { true })
            } catch {
                Issue.record("Worker failed: \(error)")
                shutdown(fd, SHUT_RDWR)
            }
        }
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(client.fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        #expect(try client.receive().0 == .ready)
        try FileManager.default.createDirectory(at: tmp.project, withIntermediateDirectories: false)
        let input = tmp.project.appendingPathComponent("file")
        try Data(repeating: 0x61, count: 900000).write(to: input)
        let file = tmp.root.appendingPathComponent("in.tar")
        try archive(tmp.project, to: file)
        let command = """
            set -e
            test "$(wc -c < file | tr -d ' ')" = 900000
            echo edited > file
            mkdir "$4"
            cp file "$4/status"
            printf '%s' "$PWD"
            exit 42
            """
        let job = Job(arguments: ["sh", "-c", command, "sh"], collectResults: true)
        try client.send(.job, JSONEncoder().encode(job))
        try client.sendFile(file)
        var log = Data()
        var code = ""
        while code.isEmpty {
            let (type, data) = try client.receive()
            switch type {
            case .log: log.append(data)
            case .results:
                let tar = tmp.root.appendingPathComponent("out.tar")
                try client.receiveFile(tar)
                let result = tmp.root.appendingPathComponent("Tests.xcresult")
                try unpack(tar, to: result)
                #expect(try String(contentsOf: result.appendingPathComponent("status"), encoding: .utf8) == "edited\n")
            case .done: code = String(decoding: data, as: UTF8.self)
            default: throw Failure("Unexpected reply")
            }
        }
        #expect(worker.wait(timeout: .now() + 2) == .success)
        #expect(code == "42")
        #expect(!log.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: String(decoding: log, as: UTF8.self)))
        #expect(try Data(contentsOf: input).count == 900000)
        #expect(FileManager.default.fileExists(atPath: tmp.root.appendingPathComponent("Tests.xcresult/status").path))
    }
}

@Test(arguments: [false, true]) func cancellationStopsJob(stopWorker: Bool) throws {
    try Workspace.withTemporaryRoot { tmp in
        let (client, server) = try pair()
        let fd = dup(server.fd)
        let stop = Progress(totalUnitCount: -1)
        let worker = DispatchGroup()
        worker.enter()
        DispatchQueue.global().async {
            defer { worker.leave() }
            do {
                let peer = try Channel(fd)
                try handleJob(peer, permitted: { !stop.isCancelled })
                Issue.record("Job kept running after cancellation.")
            } catch {
                #expect(String(describing: error).contains("Job cancelled"))
            }
        }
        #expect(try client.receive().0 == .ready)
        try FileManager.default.createDirectory(at: tmp.project, withIntermediateDirectories: false)
        let file = tmp.root.appendingPathComponent("in.tar")
        try archive(tmp.project, to: file)
        let job = Job(arguments: ["sh", "-c", "printf %s \"$PWD\"; exec sleep 20"], collectResults: false)
        try client.send(.job, JSONEncoder().encode(job))
        try client.sendFile(file)
        let (type, data) = try client.receive()
        #expect(type == .log)
        let path = String(decoding: data, as: UTF8.self)
        #expect(FileManager.default.fileExists(atPath: path))
        if stopWorker { stop.cancel() } else { shutdown(client.fd, SHUT_RDWR) }
        #expect(worker.wait(timeout: .now() + 4) == .success)
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}

@Test func peerIdentity() throws {
    // Use a real named socket to exercise the same kernel credentials as a
    // worker without starting a worker or accepting any external commands.
    try Workspace.withTemporaryRoot { tmp in
        let path = "/private/tmp/mc-test-" + UUID().uuidString
        let server = try Channel()
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                try #require(bind(server.fd, addr, length) == 0)
                defer { unlink(path) }
                try #require(chmod(path, 0o600) == 0)
                try #require(listen(server.fd, 1) == 0)
                let client = try Channel()
                try #require(connect(client.fd, addr, length) == 0)
                let incoming = try Channel(accept(server.fd, nil, nil))
                try client.authenticate(getuid())
                try incoming.authenticate(getuid())
                #expect(throws: Failure.self) { try incoming.authenticate(getuid() + 1) }
            }
        }
    }
}
