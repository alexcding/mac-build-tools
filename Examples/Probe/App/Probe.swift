#if os(macOS)
import AppKit

// The same AppKit controls are used by the normal Mac app and by the
// cooperating offscreen process. The latter never orders a window on screen.
@MainActor
final class ProbeForm: NSView {
    let phrase = NSTextField(string: "")
    let confirm = NSButton(title: "Confirm", target: nil, action: nil)
    let result = NSTextField(labelWithString: "")

    override init(frame: CGRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: "Background input check")
        title.font = .systemFont(ofSize: 23, weight: .semibold)
        title.frame = NSRect(x: 30, y: 174, width: 380, height: 32)
        phrase.placeholderString = "Test phrase"
        phrase.setAccessibilityIdentifier("phrase")
        phrase.frame = NSRect(x: 30, y: 128, width: 380, height: 26)
        confirm.setAccessibilityIdentifier("confirm")
        confirm.target = self
        confirm.action = #selector(accept)
        confirm.frame = NSRect(x: 24, y: 76, width: 110, height: 36)
        phrase.target = self
        phrase.action = #selector(accept)
        result.frame = NSRect(x: 30, y: 34, width: 380, height: 24)
        for view in [title, phrase, confirm, result] { addSubview(view) }
    }

    required init?(coder: NSCoder) { nil }
    @objc private func accept() { result.stringValue = phrase.stringValue }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }

    func publish(_ url: URL) throws {
        guard window == nil, let bitmap = bitmapImageRepForCachingDisplay(in: bounds) else { throw CocoaError(.fileWriteUnknown) }
        cacheDisplay(in: bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        // Foundation's default replacement directory can be outside the write filter.
        let temp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try png.write(to: temp, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    func serve(at url: URL) throws {
        struct Input: Decodable { let phrase: String?; let confirm: Bool? }
        try publish(url)
        while let line = readLine() {
            try autoreleasepool {
                let input = try JSONDecoder().decode(Input.self, from: Data(line.utf8))
                if let text = input.phrase { phrase.stringValue = text }
                if input.confirm == true {
                    confirm.performClick(nil)
                    guard result.stringValue == phrase.stringValue else { throw CocoaError(.validationMissingMandatoryProperty) }
                }
                try publish(url)
            }
        }
    }
}

#if !TESTRELAY_UNIT_TESTS
@main
@MainActor
struct Probe {
    static func main() throws {
        let app = NSApplication.shared
        let panel = ProbeForm(frame: NSRect(x: 0, y: 0, width: 440, height: 238))
        if CommandLine.arguments.contains("--testrelay-offscreen") {
            app.setActivationPolicy(.prohibited)
            guard let path = ProcessInfo.processInfo.environment["TESTRELAY_FRAME"] else { exit(2) }
            do { try panel.serve(at: URL(fileURLWithPath: path)) }
            catch {
                FileHandle.standardError.write(Data("DesktopProbe: \(error)\n".utf8))
                exit(1)
            }
            return
        }
        // In the background trial the app must own a real NSWindow from the
        // start, but must never activate itself or fall back to a host screen.
        if let target = ProcessInfo.processInfo.environment["TESTRELAY_DISPLAY_ID"] {
            app.setActivationPolicy(.accessory)
            guard let id = UInt32(target), id != 0, id != CGMainDisplayID(),
                  CGDisplayIsActive(id) != 0, CGDisplayIsInMirrorSet(id) == 0,
                  let screen = NSScreen.screens.first(where: {
                      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
                  }) else { exit(2) }
            let window = NSWindow(contentRect: panel.bounds, styleMask: [.titled, .closable],
                                  backing: .buffered, defer: false, screen: screen)
            window.isReleasedWhenClosed = false
            window.title = "TestRelay Desktop Probe"
            window.contentView = panel
            let size = window.frame.size
            let origin = CGPoint(x: screen.visibleFrame.midX - size.width / 2,
                                 y: screen.visibleFrame.midY - size.height / 2)
            window.setFrameOrigin(origin)
            guard screen.frame.contains(window.frame) else { exit(2) }
            window.orderFrontRegardless()
            let parent = getppid()
            _ = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
                if getppid() != parent || CGDisplayIsActive(id) == 0 || CGDisplayIsInMirrorSet(id) != 0 { exit(0) }
            }
            let observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                object: app, queue: .main) { _ in exit(3) }
            withExtendedLifetime((window, observer)) { app.run() }
            return
        }
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: panel.bounds, styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "TestRelay Desktop Probe"
        window.contentView = panel
        window.center()
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                               queue: .main) { _ in NSApp.terminate(nil) }
        window.makeKeyAndOrderFront(nil)
        app.activate()
        withExtendedLifetime((window, observer)) { app.run() }
    }
}

#endif

#else
import SwiftUI

@main
struct Probe: App {
    @State private var text = ""
    @State private var result = ""

    var body: some Scene {
        WindowGroup { form }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Background input check").font(.title2.bold())
            TextField("Test phrase", text: $text)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityIdentifier("phrase")
            Button("Confirm") { result = text }.accessibilityIdentifier("confirm")
            Text(result)
        }.padding(32)
    }
}
#endif
