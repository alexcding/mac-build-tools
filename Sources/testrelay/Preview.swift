import Darwin
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

// A separate, per-job connection keeps capture off the log and result stream.
// The only viewer is the login that submitted this particular job.
final class PreviewServer {
    private let channel: Channel
    private let viewer: uid_t
    private let enabled: Bool
    private let path: String
    private let active = Progress(totalUnitCount: -1)
    private let slot = DispatchSemaphore(value: 1)

    static func start(id: UUID?, viewer: uid_t?, enabled: Bool) -> PreviewServer? {
        guard let id, let viewer, viewer != getuid() else { return nil }
        do { return try PreviewServer(id: id, viewer: viewer, enabled: enabled) }
        catch { report("Desktop previews unavailable: \(error)"); return nil }
    }

    private init(id: UUID, viewer: uid_t, enabled: Bool) throws {
        self.viewer = viewer
        self.enabled = enabled
        path = Activity.previewPath(id)
        channel = try Channel()
        try channel.listenForJobs(at: path)
        _ = fcntl(channel.fd, F_SETFL, O_NONBLOCK)
    }

    func stopServing() {
        active.cancel()
        unlink(path)
    }

    func acceptIfRequested() {
        var event = pollfd(fd: channel.fd, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 0) > 0 else { return }
        let fd = accept(channel.fd, nil, nil)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, 0)
        guard slot.wait(timeout: .now()) == .success else { close(fd); return }
        Task.detached(priority: .utility) { [active, viewer, enabled, slot] in
            defer { slot.signal() }
            guard let peer = try? Channel(fd), (try? peer.authenticate(viewer)) != nil else { return }
            peer.limitWait(seconds: 2)
            do {
                guard enabled else { throw Failure("Enable desktop previews in the worker account.") }
                guard !active.isCancelled, backgroundLogin() else { return }
                guard CGPreflightScreenCaptureAccess() else {
                    throw Failure("Allow Screen Recording for Mac Build Tools in the worker account.")
                }
                let jpeg = try await Self.capture()
                guard !active.isCancelled, backgroundLogin(), !peer.disconnected else { return }
                try peer.send(.preview, jpeg)
            } catch {
                let reason = (error as? Failure)?.description ?? "This desktop is unavailable for screen capture."
                try? peer.send(.error, Data(reason.utf8))
            }
        }
    }

    private static func capture() async throws -> Data {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
              display.width > 0, display.height > 0, backgroundLogin() else {
            throw Failure("No display available in this background login.")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let scale = min(1, 1024.0 / Double(max(display.width, display.height)))
        config.width = max(1, Int(Double(display.width) * scale))
        config.height = max(1, Int(Double(display.height) * scale))
        config.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return try encode(image)
    }

    static func encode(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Failure("Could not encode the preview.") }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw Failure("Could not encode the preview.") }
        return data as Data
    }
}

enum CardContent: Sendable, Equatable {
    case files([String])
    case image(Data)
    case unavailable(String)

    static func load(_ job: Activity) -> Self {
        if let folder = job.workspace {
            let frame = folder.deletingLastPathComponent().appendingPathComponent("frame.png")
            let fd = open(frame.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd >= 0 {
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var info = stat()
                if fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                   info.st_size > 0, info.st_size <= 8_388_608,
                   let data = try? file.read(upToCount: Int(info.st_size)), data.count == info.st_size,
                   data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) {
                    return .image(data)
                }
            }
            if job.kind == .offscreen { return .unavailable("Waiting for a frame…") }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
                return .unavailable("Workspace unavailable")
            }
            return .files(Array(names.filter { !$0.hasPrefix(".") }.sorted().prefix(4)))
        }
        do {
            guard let name = job.worker else { throw Failure("No worker connected.") }
            let uid = try userID(name)
            guard uid != getuid() else { throw Failure("Desktop previews require another login.") }
            let peer = try Channel()
            peer.limitWait(seconds: 3)
            try peer.connectTo(uid, path: job.previewPath)
            let (kind, data) = try peer.receive()
            guard kind == .preview, !data.isEmpty else { throw Failure("No preview received.") }
            return .image(data)
        } catch {
            return .unavailable((error as? Failure)?.description ?? "Preview unavailable")
        }
    }
}

// Exercise the same authenticated, per-job channel as a menu card, with no
// project transfer, app launch or image on disk.
func verifyPreview(_ user: String) throws {
    let peer = try connectWorker(user, timeout: 4)
    defer { shutdown(peer.fd, SHUT_RDWR) }
    let job = Activity(kind: .desktop, worker: user, project: "Preview check")
    try peer.send(.checkPreview, JSONEncoder().encode(job.id))
    guard try peer.receive().0 == .ready else { throw Failure("Unexpected preview response.") }
    let size = try validateFrame(CardContent.load(job))
    print("Received and decoded a \(size.width) × \(size.height) worker preview. No image saved.")
}

func validateFrame(_ content: CardContent) throws -> (width: Int, height: Int) {
    if case .unavailable(let reason) = content { throw Failure(reason) }
    guard case .image(let data) = content,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          (1...1024).contains(width), (1...1024).contains(height),
          CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil
    else { throw Failure("The worker did not return a decodable desktop preview.") }
    return (width, height)
}
