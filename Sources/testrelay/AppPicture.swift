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

    private static func watched(_ frame: URL) -> Bool {
        let mark = frame.deletingPathExtension().appendingPathExtension("watch")
        // Read anew each time. A URL keeps the first answer it was given.
        guard let date = try? FileManager.default.attributesOfItem(atPath: mark.path)[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(date) < 8
    }

    /// `_app-live` says whether pictures are allowed. `_app-live FOLDER FILE` keeps the file current while someone looks,
    /// until its input closes. Each line of its input is a click or key for the app, and its first line of output says
    /// whether it takes any.
    static func live(_ arguments: [String]) -> Never {
        guard allowed else { report("Screen Recording is off for Mac Build Tools."); exit(4) }
        guard arguments.count == 2 else { exit(0) }
        let folder = arguments[0], file = URL(fileURLWithPath: arguments[1])
        let place = OSAllocatedUnfairLock(initialState: CGRect.null)
        print(AppInputPoster.allowed ? "input" : "watch")
        fflush(stdout)
        Thread.detachNewThread {
            let poster = AppInputPoster(folder: folder), decoder = JSONDecoder()
            while let line = readLine() {
                guard AppInputPoster.allowed, let input = try? decoder.decode(AppInput.self, from: Data(line.utf8)) else { continue }
                poster.post(input, area: place.withLock { $0 })
            }
            poster.post(AppInput(kind: .release), area: .null)
            exit(0)
        }
        Task {
            var last: Data?
            while true {
                guard watched(file) else { try? await Task.sleep(for: .milliseconds(300)); continue }
                let next = ContinuousClock.now + .milliseconds(100)
                // A window that opens or closes meanwhile is a failure of this picture alone.
                if let (image, area) = try? await picture(folder: folder) {
                    place.withLock { $0 = area }
                    if let pixels = image.dataProvider?.data as Data?, pixels != last, let data = jpeg(image),
                       (try? data.write(to: file, options: .atomic)) != nil { last = pixels }
                }
                try? await Task.sleep(until: next)
            }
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
