import AppKit
import UniformTypeIdentifiers
import DisplayBridge
import ScreenCaptureKit
import SwiftUI

// Capture is scoped to the display created by this window. Never substitute
// the main display or display zero when a screen is missing or mirrored.
struct DisplayTarget {
    static func allowed(_ id: CGDirectDisplayID, previous: Set<CGDirectDisplayID>,
                        main: CGDirectDisplayID, mirrored: Bool) -> Bool {
        id != 0 && id != main && !previous.contains(id) && !mirrored
    }

    static func frame(for window: NSRect, in visible: NSRect) -> NSRect {
        let w = min(visible.width, window.width)
        let h = min(visible.height, window.height)
        return NSRect(x: visible.midX - w / 2, y: visible.midY - h / 2, width: w, height: h).integral
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

@MainActor
final class VirtualDesktop: NSObject, ObservableObject, NSWindowDelegate {
    // A viewer's source cannot change after creation. A failed guest must
    // never start a host workspace or fall through to screen capture.
    let guest: IsolatedMac?

    let background: Bool
    private var parking: DisplayParking?
    private var foregroundCheck: ForegroundCheck?

    init(guest: IsolatedMac? = nil, background: Bool = false) {
        self.background = background && guest == nil
        self.guest = guest
        super.init()
    }

    let renderer = DisplayRenderer()
    private(set) var frame: DisplayFrame? {
        get { renderer.frame }
        set {
            if (newValue == nil) != (renderer.frame == nil) { objectWillChange.send() }
            renderer.frame = newValue
        }
    }
    @Published private(set) var message = "Connecting the virtual display…"
    @Published private(set) var failed = false
    private var window: NSWindow?
    private var display: MCDisplay?
    private var previous: Set<CGDirectDisplayID> = []
    private var stream: SCStream?
    private var frames: DesktopFrames?
    private var startup: Task<Void, Never>?
    private var generation = 0
    private var target: NSScreen? { NSScreen.screens.first { $0.displayID == display?.identifier } }

    @Published private(set) var status = "Waiting for virtual display"
    @Published private(set) var active = false
    @Published private(set) var trusted = false
    private var session: DesktopApp?
    @Published private(set) var files: DesktopWorkspace?
    private var watcher: Task<Void, Never>?
    private var backdrop: NSPanel?
    private var checking = false
    private var didStart = false

    private var script: DesktopScript?
    private var signals: [DispatchSourceSignal] = []

    func preview(for id: UUID) -> Data? {
        guard id == activity?.id else { return nil }
        if guest != nil { return nil }
        if let display, let frame, safe(display.identifier) { return frame.thumbnail() }
        // The menu preview comes from our content view alone, on demand.
        guard display == nil, let view = window?.contentView, !view.bounds.isEmpty,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.65])
    }

    private func watchTermination() {
        guard signals.isEmpty else { return }
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                if self?.guest != nil {
                    // Not from this main queue block, which would hold up the tasks that stop the VM.
                    RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
                    return
                }
                self?.end()
                exit(128 + number)
            }
            source.resume()
            signals.append(source)
        }
    }

    func check(_ script: DesktopScript?) {
        self.script = script
        checking = true
        if background { foregroundCheck = ForegroundCheck() }
        start()
    }

    private func connected() {
        guard let screen = target, !didStart else { return }
        didStart = true
        if self.background { return }
        let background = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        background.hidesOnDeactivate = false
        background.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        background.backgroundColor = NSColor(srgbRed: 0.08, green: 0.15, blue: 0.24, alpha: 1)
        background.ignoresMouseEvents = true
        background.setFrame(screen.frame, display: false)
        background.orderFrontRegardless()
        backdrop = background
        launch(script?.app)
    }

    func choose() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.prompt = "Launch in workspace"
        picker.message = "Use a trusted native app. It can activate itself or change shared settings through system services. Close the session to discard its temporary files."
        if picker.runModal() == .OK, let url = picker.url { launch(url) }
    }

    func launch(_ bundle: URL?) {
        // In the trial we need a PID before starting the filtered stream.
        // Only the bundled probe can be launched this way.
        if background {
            guard bundle == backgroundProbe, session == nil else { return }
        } else if frame == nil { return }
        guard let id = display?.identifier, safe(id) else { return }
        if files == nil {
            do { files = try DesktopWorkspace(display: id, hasViewer: window != nil) }
            catch { fail(String(describing: error)); return }
        }
        guard let files else { return }
        trusted = AXIsProcessTrusted()
        guard trusted else {
            status = "Allow Accessibility, then retry the test app."
            if checking { fail(status) }
            return
        }
        do {
            closeApp()
            let child = try DesktopApp(display: id, bundle: bundle, desktop: files)
            files.updateApp(child, bundle: bundle)
            session = child
            sessionID = UUID()
            active = true
            status = "Waiting for a test window…"
            watcher = Task { [weak self] in
                var seen = false
                var count = 0
                var retries = 0
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .milliseconds(180))
                        guard let self, self.session === child else { return }
                        guard self.safe(id), let screen = self.target else {
                            self.fail("Virtual display changed. Reconnect to continue.")
                            return
                        }
                        let bounds = CGDisplayBounds(id)
                        if bounds != child.bounds {
                            guard !self.checking, bounds.size == child.bounds.size else {
                                throw Failure("Virtual display changed. App stopped.")
                            }
                            self.backdrop?.setFrame(screen.frame, display: false)
                            child.relocate(to: bounds)
                            self.sessionID = UUID()
                        }
                        count += 1
                        // WindowServer and AX can report different origins for a
                        // few frames when a display is attached or removed. Never
                        // accept input until every managed window is in bounds.
                        let placed: CGRect?
                        do {
                            placed = try child.placeWindows()
                        } catch is DesktopApp.WindowPlacementFailure where !self.checking && retries < 3 {
                            retries += 1
                            self.active = false
                            self.status = "Placing test window…"
                            continue
                        }
                        if let rect = placed {
                            if self.background && self.frame == nil { continue }
                            if retries > 0 {
                                self.active = true
                                self.status = "Test window ready."
                                retries = 0
                            }
                            if !seen {
                                self.status = "Click a field to type or drag a window by its title bar."
                                seen = true
                                report("Managed window on display \(id) · \(rect)")
                                if self.checking { try await self.verify(child, rect: rect) }
                            }
                        } else if count > 45 || seen {
                            throw Failure("No accessible test window. App stopped.")
                        }
                    } catch {
                        guard !Task.isCancelled, let self, self.session === child else { return }
                        self.closeApp()
                        self.status = String(describing: error)
                        if self.checking || self.background { self.fail(self.status) }
                        else { report(self.status) }
                        return
                    }
                }
            }
        } catch {
            status = String(describing: error)
            if checking { fail(status) }
        }
    }

    private func verify(_ child: DesktopApp, rect: CGRect) async throws {
        guard let files else { throw Failure("No active workspace.") }
        let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let cursor = NSEvent.mouseLocation
        func validate() throws -> CGRect {
            try foregroundCheck?.validate()
            guard let id = display?.identifier, safe(id), CGDisplayBounds(id) == child.bounds,
                  let window = try child.placeWindows(), session === child, frame != nil,
                  let location = CGEvent(source: nil)?.location, !child.bounds.contains(location) else {
                throw Failure("Display, window or physical pointer check failed.")
            }
            return window
        }
        if let script {
            for (index, step) in script.steps.enumerated() {
                let box = try validate()
                switch step.action {
                case .click:
                    let point = try step.location(in: box)
                    _ = try child.click(point)
                case .text: try child.setText(step.value ?? "")
                case .expect:
                    guard try child.value(at: step.location(in: box)) == step.value else {
                        throw Failure("Unexpected control value at step \(index + 1).")
                    }
                case .run:
                    try await files.runStep(step.value ?? "", timeout: step.milliseconds ?? 30000) {
                        _ = try validate()
                    }
                case .wait:
                    try await Task.sleep(for: .milliseconds(step.milliseconds ?? 0))
                }
                report("Step \(index + 1) · \(step.action.rawValue)")
                try await Task.sleep(for: .milliseconds(100))
            }
        } else if background {
            let box = try validate()
            let field = CGPoint(x: box.minX + 90, y: box.maxY - 141)
            _ = try child.click(field)
            _ = try validate()
            try child.setText("Mac Build Tools background")
            _ = try validate()
            _ = try child.click(CGPoint(x: box.minX + 80, y: box.maxY - 94))
            try await Task.sleep(for: .milliseconds(300))
            let placed = try validate()
            guard try child.value(at: CGPoint(x: placed.minX + 80, y: placed.maxY - 46)) == "Mac Build Tools background"
            else { throw Failure("The native app did not confirm the edit.") }
            report("DesktopProbe.app confirmed the background edit and button press.")
            if ProcessInfo.processInfo.environment["MBT_TEST_OBSERVER"] == "1" {
                // The opt-in wrapper acknowledges this PID over its input
                // pipe only after verifying the XCUITest result bundle.
                report("Observer ready \(child.process.processIdentifier)")
                let deadline = ContinuousClock.now.advanced(by: .seconds(45))
                var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                while poll(&input, 1, 0) == 0 {
                    guard ContinuousClock.now < deadline else { throw Failure("Observer timed out.") }
                    try await Task.sleep(for: .milliseconds(75))
                    try foregroundCheck?.validate()
                    guard child.process.isRunning, let id = display?.identifier, safe(id) else {
                        throw Failure("The background test app or display disappeared.")
                    }
                }
                var ack: UInt8 = 0
                guard input.revents & Int16(POLLIN) != 0, read(STDIN_FILENO, &ack, 1) == 1, ack == 1 else {
                    throw Failure("XCUITest did not confirm the result.")
                }
            }
        } else {
            _ = try validate()
            try InputSurface.check(self, child: child, rect: rect)
            try await Task.sleep(for: .milliseconds(450))
            let moved = try validate()
            let output = CGPoint(x: moved.minX + 77, y: moved.maxY - 63)
            guard try child.value(at: output) == "Received Hello" else {
                throw Failure("Could not confirm the field edit and button press.")
            }
        }
        _ = try validate()
        let same = cursor == NSEvent.mouseLocation && foregroundCheck?.moved != true
        let root = files.workspace.root
        let foreground = before == NSWorkspace.shared.frontmostApplication?.processIdentifier
        end()
        guard !FileManager.default.fileExists(atPath: root.path), !child.process.isRunning else {
            report("Cleanup incomplete.")
            exit(1)
        }
        if let foregroundCheck {
            do { try foregroundCheck.validate() } catch { report(String(describing: error)); exit(1) }
            if foregroundCheck.moved {
                report("Movement detected on the original displays. Unchanged pointer position could not be verified.")
            }
        }
        report("PASS · Verified result on virtual display · Same foreground app: \(foreground) · Pointer on host at checks · Same position: \(same) · Workspace deleted")
        exit(0)
    }

    func stopApp() {
        closeApp()
        files?.finish()
        files = nil
        status = display == nil ? "Workspace deleted." : "Workspace deleted. Select a test app to start again."
    }

    private func closeApp() {
        watcher?.cancel()
        watcher = nil
        session?.finish()
        if session != nil { files?.updateApp(nil) }
        session = nil
        active = false
        status = "No test app running."
    }

    private func act(_ action: (DesktopApp) throws -> String) {
        guard active, let child = session, let id = display?.identifier, safe(id),
              CGDisplayBounds(id) == child.bounds, frame != nil else { return }
        do {
            guard try child.placeWindows() != nil else { throw Failure("No window available.") }
            let result = try action(child)
            if result != status { status = result }
        } catch { status = String(describing: error) }
    }

    var activity: Activity? { guest?.activity ?? files?.activity }
    private(set) var sessionID = UUID()

    func select(_ normalized: CGPoint) -> (accepted: Bool, field: DesktopApp.Editor?) {
        var field: DesktopApp.Editor?
        var accepted = false
        act { child in
            let message = try child.click(child.point(normalized))
            field = try child.editor()
            accepted = true
            return message
        }
        return (accepted, field)
    }

    @discardableResult
    func type(_ text: String) -> Bool {
        var success = false
        act { child in
            try child.setText(text)
            success = true
            return "Editing · Escape releases the keyboard"
        }
        return success
    }

    func submit() {
        act { child in
            try child.pressDefault()
            return "Default button pressed."
        }
    }

    func sendKey(_ event: NSEvent) {
        act { child in
            try child.sendKey(event.keyCode, modifiers: event.modifierFlags, characters: event.characters)
            return "Key sent to the test app."
        }
    }

    func showMenu(_ p: CGPoint) {
        act { child in
            try child.contextMenu(child.point(p))
            return "Requested a context menu."
        }
    }

    func beginDrag(_ p: CGPoint) {
        act { child in
            try child.startDrag(child.point(p))
            return "Dragging"
        }
    }

    func drag(_ p: CGPoint) {
        act { child in
            try child.drag(to: child.point(p))
            return "Dragging"
        }
    }

    func endDrag() { session?.endDrag() }

    func scroll(_ p: CGPoint, dx: CGFloat, dy: CGFloat) {
        act { child in
            try child.scroll(at: child.point(p), dx: dx, dy: dy)
            return "Scrolled test app."
        }
    }

    // A CLI viewer and the menu app can be separate processes. A request
    // can only reveal the matching existing window, never start a new job.
    private static let revealRequest = Notification.Name("com.alexcding.macbuildtools.reveal")

    func reveal(_ id: UUID) {
        if activity?.id == id { window?.showSession() }
        else {
            DistributedNotificationCenter.default().postNotificationName(
                Self.revealRequest, object: id.uuidString, userInfo: nil, deliverImmediately: true)
        }
    }

    @objc private func revealRequested(_ notification: Notification) {
        guard let id = notification.object as? String, activity?.id.uuidString == id else { return }
        window?.showSession()
    }

    @Published var resolution = ViewerResolution.automatic
    @Published private(set) var isFullScreen = false
    var hasCanvas: Bool { !background && window != nil && display == nil && (files != nil || guest?.machine != nil) }
    var isKeyViewer: Bool { window?.isKeyWindow == true }

    func endTrial() { window?.close() }
    func toggleFullScreen() { window?.toggleViewerFullScreen() }

    // A CLI preview stays out of the foreground until a person selects it.
    // Once selected it needs a normal application menu and native Spaces.
    func windowDidBecomeKey(_ notification: Notification) {
        if window is NSPanel { return }
        if NSApp.activationPolicy() == .accessory { NSApp.setActivationPolicy(.regular) }
    }

    func windowDidEnterFullScreen(_ notification: Notification) { isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { isFullScreen = false }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { isFullScreen = false }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { isFullScreen = true }

    func startEmbedded(unitPreview: Bool = false) {
        guard guest == nil, display == nil, files == nil, !checking else { return }
        watchTermination()
        do {
            let workspace = try DesktopWorkspace(display: nil, hasViewer: true)
            if unitPreview { workspace.runUnitTest() }
            files = workspace
            status = "Viewer only"
        } catch { status = String(describing: error) }
    }

    // The helper draws its AppKit form offscreen. Keep the preview in the
    // current Space even when the foreground app is in full screen.
    private func showProbePanel() {
        startEmbedded()
        let panel = NSPanel(contentRect: .zero,
                            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "Mac Build Tools • App Preview"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: Group {
            if let files { ProbeWindow(desktop: files, standalone: true) }
            else { Text(status).padding() }
        })
        // The initial loading spinner has a tiny intrinsic height. Size the
        // panel for the complete 440 × 238 form before the first frame.
        content.sizingOptions = []
        panel.contentView = content
        files?.probe.installToolbar(on: panel)
        panel.contentMinSize = NSSize(width: 440, height: 238)
        panel.setContentSize(NSSize(width: 760, height: 432))
        if let screen = NSScreen.screens.first(where: { $0.displayID == CGMainDisplayID() }) {
            let area = screen.visibleFrame.insetBy(dx: 24, dy: 24)
            panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - panel.frame.width, y: area.maxY))
        }
        panel.delegate = self
        window = panel
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(revealRequested(_:)),
                                                             name: Self.revealRequest, object: nil)
        panel.orderFrontRegardless()
    }

    func open(extended: Bool = false, unitPreview: Bool = false) {
        if let window { window.showSession(); return }
        if background && !extended { showProbePanel(); return }
        let content: AnyView
        if let guest {
            watchTermination()
            guest.prepareLibrary()
            content = AnyView(IsolatedMacView(desktop: self, guest: guest))
        } else {
            content = extended ? AnyView(DesktopView(model: self)) : AnyView(NativeDesktopView(model: self))
        }
        let controller = NSHostingController(rootView: content)
        controller.sizingOptions = [.minSize]
        let viewer = NSWindow(contentViewController: controller)
        viewer.title = "Mac Build Tools • Virtual Desktop"
        viewer.isReleasedWhenClosed = false
        viewer.configureViewer()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(revealRequested(_:)),
                                                             name: Self.revealRequest, object: nil)
        viewer.delegate = self
        viewer.acceptsMouseMovedEvents = true
        let available = viewer.screen?.visibleFrame.size ?? .init(width: 1280, height: 800)
        viewer.setContentSize(.init(width: min(unitPreview ? 960 : 1240, available.width - 40),
                                    height: min(unitPreview ? 650 : 730, available.height - 60)))
        viewer.center()
        self.window = viewer
        if unitPreview || guest != nil || background {
            // Automation may open the viewer while someone types in another app.
            if background { viewer.title = "Mac Build Tools • Background Mac App" }
            else { viewer.title = guest != nil ? "Mac Build Tools • Isolated Mac" : "Mac Build Tools • AppKit Unit Test" }
            viewer.orderFrontRegardless()
        } else {
            viewer.showSession()
        }
        if guest != nil { return }
        if extended { start() } else { startEmbedded(unitPreview: unitPreview) }
    }

    func start() {
        guard guest == nil else { return }
        end()
        watchTermination()
        failed = false
        message = "Connecting the virtual display…"
        guard CGPreflightScreenCaptureAccess() || (!checking && CGRequestScreenCaptureAccess()) else {
            fail("Allow Screen Recording for Mac Build Tools in System Settings, then reopen the app.")
            return
        }
        if background {
            guard AXIsProcessTrusted() else { fail("Background input requires Accessibility permission."); return }
            guard let plan = DisplayParking(hosts: DisplayParking.layout(), size: CGSize(width: 1440, height: 900)) else {
                fail("Cannot determine a safe display position.")
                return
            }
            parking = plan
            previous = Set(plan.hosts.keys)
        } else {
            previous = Set(NSScreen.screens.map(\.displayID))
        }
        guard let display = MCDisplay(width: 1440, height: 900) else {
            fail("macOS could not create an extra display.")
            return
        }
        self.display = display
        let id = display.identifier
        let token = generation
        startup = Task { [weak self] in
            guard let self else { return }
            do {
                let filter = try await self.captureFilter(id, token: token)
                guard self.generation == token else { return }
                guard self.safe(id) else { throw Failure("Display changed before capture.") }
                let configuration = SCStreamConfiguration()
                configuration.width = 1440
                configuration.height = 900
                configuration.minimumFrameInterval = DesktopFrames.interval
                configuration.queueDepth = 3
                configuration.showsCursor = false
                configuration.capturesAudio = false
                configuration.pixelFormat = kCVPixelFormatType_32BGRA
                let output = DesktopFrames { [weak self] image in
                    guard let self, self.generation == token else { return }
                    guard let image, self.safe(id) else { self.fail("Display disconnected. Reconnect to continue."); return }
                    if self.frame == nil { report("Virtual display \(id) live • \(image.width) × \(image.height)") }
                    self.frame = image
                    if !self.didStart { self.connected() }
                }
                let capture = SCStream(filter: filter, configuration: configuration, delegate: output)
                try capture.addStreamOutput(output, type: .screen,
                    sampleHandlerQueue: DispatchQueue(label: "com.alexcding.macbuildtools.display", qos: .userInteractive))
                self.frames = output
                self.stream = capture
                try await capture.startCapture()
                guard self.generation == token else { try? await capture.stopCapture(); return }
                try await Task.sleep(for: .seconds(5))
                if !self.didStart && self.generation == token { self.fail("No frames received. Check Screen Recording access.") }
            } catch {
                guard self.generation == token else { return }
                self.fail((error as? Failure)?.description ?? error.localizedDescription)
            }
        }
    }

    private var backgroundProbe: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DesktopProbe.app")
    }

    private func captureFilter(_ id: CGDirectDisplayID, token: Int) async throws -> SCContentFilter {
        var positioned = false
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(75))
            guard token == generation else { throw CancellationError() }
            try foregroundCheck?.validate()
            guard target != nil, independent(id) else { continue }
            if let parking, !positioned {
                try parking.apply(to: id)
                positioned = true
                continue
            }
            guard safe(id) else { continue }
            if background, session == nil {
                let app = backgroundProbe
                guard Bundle(url: app)?.bundleIdentifier == "com.alexcding.macbuildtools.probe" else {
                    throw Failure("Use the packaged Mac Build Tools app for the background trial.")
                }
                report("Background display \(id) at \(CGDisplayBounds(id)) · no shared edges")
                launch(app)
                guard session != nil else { throw Failure(status) }
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard token == generation else { throw CancellationError() }
            guard safe(id), let source = content.displays.first(where: { $0.displayID == id }) else { continue }
            if !background { return SCContentFilter(display: source, excludingWindows: []) }
            // Never include another application's pixels, even if its window
            // appears on this display while we are running.
            guard let child = session, child.process.isRunning,
                  let app = content.applications.first(where: { $0.processID == child.process.processIdentifier }),
                  content.windows.contains(where: { $0.owningApplication?.processID == app.processID &&
                      $0.windowLayer == 0 && child.bounds.contains($0.frame) }) else { continue }
            return SCContentFilter(display: source, including: [app], exceptingWindows: [])
        }
        throw Failure("Couldn’t verify the virtual display and window. Capture stopped.")
    }

    private func independent(_ id: CGDirectDisplayID) -> Bool {
        display?.identifier == id && CGDisplayIsActive(id) != 0 && DisplayTarget.allowed(id, previous: previous,
            main: CGMainDisplayID(), mirrored: CGDisplayIsInMirrorSet(id) != 0)
    }

    private func safe(_ id: CGDirectDisplayID) -> Bool {
        independent(id) && (!background || parking?.matches(id, layout: DisplayParking.layout()) == true)
    }

    private func fail(_ reason: String) {
        report(reason)
        end()
        message = reason
        failed = true
        if checking { exit(1) }
    }

    func end() {
        if let guest, guest.busy { Task { await guest.stop() } }
        generation += 1
        stopApp()
        backdrop?.orderOut(nil)
        backdrop = nil
        didStart = false
        startup?.cancel()
        startup = nil
        if let stream { Task { try? await stream.stopCapture() } }
        stream = nil
        frames = nil
        frame = nil
        display = nil
        parking = nil
    }

    func windowWillClose(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(self, name: Self.revealRequest, object: nil)
        end()
        isFullScreen = false
        window = nil
    }
}

private struct DesktopView: View {
    @ObservedObject var model: VirtualDesktop
    @State private var showFiles = true
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(model.failed ? .orange : model.frame == nil ? .secondary : .green).frame(width: 8, height: 8)
                Text(model.failed ? "Disconnected" : model.frame == nil ? "Connecting" : "Live").fontWeight(.medium)
                Text("1440 × 900").foregroundStyle(.secondary)
                Spacer()
                if model.frame != nil {
                    if !model.trusted {
                        Button("Accessibility settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                        }
                    }
                    if model.background {
                        Text("DesktopProbe.app · Background").fontWeight(.medium)
                    } else {
                        Button("Test app") { model.launch(nil) }
                        Button("Open app…") { model.choose() }
                    }
                    if model.files != nil {
                        if !model.background {
                            Toggle(isOn: $showFiles) {
                                Label("Files & Scripts", systemImage: "sidebar.right")
                            }.toggleStyle(.button)
                        }
                        Button("Stop & delete") { if model.background { model.endTrial() } else { model.stopApp() } }
                    }
                    FullScreenButton(isFullScreen: model.isFullScreen, action: model.toggleFullScreen)
                }
            }.padding(.horizontal, 16).frame(height: 46)
            HStack(spacing: 0) {
                preview
                if !model.background, showFiles, let files = model.files {
                    Divider()
                    WorkspacePanel(desktop: files).id(files.id)
                        .frame(width: 358)
                }
            }
            Divider()
            if model.frame != nil {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.status).font(.callout).lineLimit(2)
                        Text(model.background ? "Shared login · Only DesktopProbe is captured · Esc releases input"
                            : "Shared login · Apps can take focus · Esc releases input")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if let job = model.activity {
                        UsageLabels(job: job).id(job.id)
                    }
                }.padding(.horizontal, 16).frame(height: 60)
            }
        }.frame(minWidth: 720, minHeight: showFiles && model.files != nil ? 580 : 460)
    }

    private var preview: some View {
        ZStack {
            Color.black
            if model.frame != nil {
                DisplayVideo(renderer: model.renderer).aspectRatio(1.6, contentMode: .fit)
                    .overlay {
                        GeometryReader { canvas in
                            if model.active {
                                ViewerInput(desktop: model).id(model.sessionID)
                                    .frame(width: canvas.size.width, height: canvas.size.height)
                            }
                        }
                    }
            } else {
                VStack(spacing: 16) {
                    if !model.failed { ProgressView() }
                    Text(model.message).multilineTextAlignment(.center)
                    if model.failed {
                        HStack {
                            if model.background && !AXIsProcessTrusted() {
                                Button("Accessibility settings") {
                                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                                }
                            }
                            Button("Screen Recording settings") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                            }
                            Button("Retry") { model.start() }
                        }
                    }
                }.padding().environment(\.colorScheme, .dark).foregroundStyle(.white)
            }
        }
    }
}
