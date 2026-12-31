import Darwin
import Foundation

func systemFailure(_ what: String) -> Failure {
    Failure("\(what): \(String(cString: strerror(errno)))")
}

func userID(_ name: String) throws -> uid_t {
    // The menu can resolve several test accounts concurrently.
    var entry = passwd()
    var result: UnsafeMutablePointer<passwd>?
    var buffer = [CChar](repeating: 0, count: 16384)
    let size = buffer.count
    guard !name.isEmpty, getpwnam_r(name, &entry, &buffer, size, &result) == 0,
          result != nil, entry.pw_uid >= 501 else {
        throw Failure("No regular account named '\(name)'. Create a dedicated Standard account in Users & Groups.")
    }
    return entry.pw_uid
}

func endpoint(_ uid: uid_t) -> String { "/private/tmp/macbuildtools-\(uid).sock" }

private func address(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let length = socklen_t(MemoryLayout<sockaddr_un>.size)
    addr.sun_len = UInt8(length)
    let bytes = Array(path.utf8) + [UInt8(0)]
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw Failure("Socket path too long.") }
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
    return withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
    }
}

// Local-only protocol. Authenticate both peers by kernel-provided UID before
// sharing source files or accepting a job. A socket's filename is no proof.
final class Channel {
    enum Kind: UInt8 { case ready = 1, job, chunk, end, log, results, done, error, preview, checkPreview }
    let fd: Int32

    init(_ descriptor: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)) throws {
        guard descriptor >= 0 else { throw systemFailure("socket") }
        fd = descriptor
        var one: Int32 = 1
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
    }

    deinit { close(fd) }

    func limitWait(seconds: Int) {
        var duration = timeval(tv_sec: seconds, tv_usec: 0)
        for direction in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, direction, &duration, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    func authenticate(_ uid: uid_t) throws {
        var actual: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(fd, &actual, &group) == 0, actual == uid else {
            throw Failure("Unexpected peer account. Connection refused.")
        }
    }

    func connectTo(_ uid: uid_t, path: String? = nil) throws {
        guard try address(path ?? endpoint(uid), { connect(fd, $0, $1) }) == 0 else {
            throw Failure("Worker offline. Start Mac Build Tools in the testing account and switch back without logging out.")
        }
        try authenticate(uid)
    }

    func listenForJobs(at path: String = endpoint(getuid())) throws {
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK else {
                throw Failure("The worker socket path is occupied.")
            }
            let probe = try Channel()
            guard try address(path, { connect(probe.fd, $0, $1) }) < 0, errno == ECONNREFUSED else {
                throw Failure("A worker is already running.")
            }
            guard unlink(path) == 0 else { throw systemFailure("Removing stale socket") }
        }
        guard try address(path, { bind(fd, $0, $1) }) == 0, chmod(path, 0o666) == 0,
              listen(fd, 4) == 0 else { throw systemFailure("Starting worker") }
    }

    var disconnected: Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        // During execution the client only reads. Any input is a cancellation.
        return poll(&p, 1, 0) > 0
    }

    func send(_ kind: Kind, _ data: Data = Data()) throws {
        guard data.count <= 1_048_576 else { throw Failure("Message too large.") }
        var size = UInt32(data.count).bigEndian
        var frame = Data([kind.rawValue])
        withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
        frame.append(data)
        try frame.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure("Peer disconnected while sending.") }
                offset += n
            }
        }
    }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < count {
                let n = read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    throw Failure("Worker did not respond in time. It may be busy with another job.")
                }
                guard n > 0 else { throw Failure("Peer disconnected while reading.") }
                offset += n
            }
        }
        return data
    }

    func receive() throws -> (Kind, Data) {
        let header = try readExactly(5)
        let size = header.dropFirst().reduce(0) { $0 * 256 + Int($1) }
        guard let kind = Kind(rawValue: header[0]), size <= 1_048_576 else { throw Failure("Invalid message.") }
        let data = try readExactly(size)
        if kind == .error { throw Failure(String(decoding: data, as: UTF8.self)) }
        return (kind, data)
    }

    func sendFile(_ file: URL) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try send(.chunk, chunk)
        }
        try send(.end)
    }

    func receiveFile(_ file: URL) throws {
        let descriptor = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw systemFailure("Creating transfer file") }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        while true {
            let (kind, data) = try receive()
            if kind == .end { return }
            guard kind == .chunk else { throw Failure("Invalid archive stream.") }
            try output.write(contentsOf: data)
        }
    }
}
