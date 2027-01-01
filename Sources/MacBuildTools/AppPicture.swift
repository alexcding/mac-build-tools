import AppKit
import Darwin
import os
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A picture of the windows of the app a run built, for the Mac that sent it. Never the desktop: a window counts
/// only when its program is inside the run's own build folder.
enum AppPicture {
    static var allowed: Bool { CGPreflightScreenCaptureAccess() }

    static func executable(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func inside(_ program: String?, _ folder: String) -> Bool {
        guard let program, let real = realpath(folder, nil) else { return false }
        defer { free(real) }
        let root = String(cString: real)
        return root.count > 1 && program.hasPrefix(root + "/")
    }

    /// Where the windows are on the display that has most of them, and nothing outside it.
    static func area(_ windows: [CGRect], displays: [CGRect]) -> (display: Int, rect: CGRect)? {
        func covered(_ display: CGRect) -> CGFloat {
            windows.reduce(0) { let part = $1.intersection(display); return $0 + (part.isNull ? 0 : part.width * part.height) }
        }
        guard let index = displays.indices.max(by: { covered(displays[$0]) < covered(displays[$1]) }), covered(displays[index]) > 0 else { return nil }
        let display = displays[index]
        let all = windows.map { $0.intersection(display) }.filter { !$0.isNull && !$0.isEmpty }.reduce(CGRect.null) { $0.union($1) }
        return (index, all.offsetBy(dx: -display.minX, dy: -display.minY).integral)
    }

    /// Returns nothing when the app has no window now.
    static func image(folder: String) async throws -> CGImage? { try await picture(folder: folder)?.image }

    /// The picture, and where on the displays it was taken.
    static func picture(folder: String) async throws -> (image: CGImage, area: CGRect)? {
        // Asking is for the person at that Mac, in Mac Build Tools, never for a test.
        guard allowed else { throw Failure("Screen Recording is off for Mac Build Tools.") }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter { window in
            guard let app = window.owningApplication, window.frame.width > 1, window.frame.height > 1 else { return false }
            return inside(executable(app.processID), folder)
        }
        guard let (index, rect) = area(windows.map(\.frame), displays: content.displays.map(\.frame)) else { return nil }
        let config = SCStreamConfiguration()
        config.sourceRect = rect
        let scale = min(2, 1600 / max(rect.width, rect.height))
        config.width = max(1, Int(rect.width * scale))
        config.height = max(1, Int(rect.height * scale))
        config.showsCursor = false
        config.backgroundColor = .black
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: content.displays[index], including: windows), configuration: config)
        let display = content.displays[index].frame
        return (image, rect.offsetBy(dx: display.minX, dy: display.minY))
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    /// `_app-live` says whether pictures are allowed. `_app-live FOLDER` writes live video of the app's windows until its input closes.
    /// Each line of its input is a click or key for the app.
    static func live(_ arguments: [String]) -> Never {
        guard allowed else { report("Screen Recording is off for Mac Build Tools."); exit(4) }
        guard arguments.count == 1 else { exit(0) }
        // Whoever watched may leave in the middle of a picture. Its input closing is what ends this.
        signal(SIGPIPE, SIG_IGN)
        let folder = arguments[0], capture = AppCapture(folder: folder)
        capture.start()
        Thread.detachNewThread {
            let poster = AppInputPoster(folder: folder), decoder = JSONDecoder()
            while let line = readLine() {
                guard let input = try? decoder.decode(AppInput.self, from: Data(line.utf8)) else { continue }
                switch input.kind {
                case .shown: capture.shown()
                case .fresh: capture.restart()
                case .size:
                    if AppInputPoster.allowed { poster.post(input, area: capture.area) }
                    capture.resized(input.key)
                default: if AppInputPoster.allowed { poster.post(input, area: capture.area) }
                }
            }
            poster.post(AppInput(kind: .release), area: .null)
            exit(0)
        }
        dispatchMain()
    }

    /// `_app-picture FOLDER FILE`. Leaves the file alone when there is nothing to show.
    static func command(folder: String, file: String) -> Never {
        Task {
            do {
                guard let image = try await image(folder: folder), let data = jpeg(image) else { exit(3) }
                try data.write(to: URL(fileURLWithPath: file), options: .atomic)
                exit(0)
            } catch { report(String(describing: error)); exit(1) }
        }
        dispatchMain()
    }
}
