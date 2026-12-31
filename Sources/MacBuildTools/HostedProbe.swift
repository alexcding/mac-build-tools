import AppKit
import ImageIO
import SwiftUI

/// One PNG per publisher, replaced atomically. No window enumeration or screen capture.
@MainActor
final class PublishedFrames: ObservableObject {
    @Published private(set) var image: CGImage?
    @Published private(set) var count = 0
    private var source: DispatchSourceFileSystemObject?
    private var lastFile: ino_t?
    private var path: URL?

    func watch(_ url: URL) {
        stop()
        path = url
        let fd = open(url.deletingLastPathComponent().path, O_DIRECTORY | O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return }
        let events = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        events.setEventHandler { [weak self] in self?.refresh() }
        events.setCancelHandler { close(fd) }
        events.resume()
        source = events
    }

    func refresh() {
        guard let path else { return }
        let fd = open(path.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, lastFile != info.st_ino,
              (1...8_388_608).contains(info.st_size),
              let bytes = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(info.st_size)),
              bytes.count == info.st_size, bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let decoder = CGImageSourceCreateWithData(bytes as CFData, nil),
              let next = CGImageSourceCreateThumbnailAtIndex(decoder, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { return }
        lastFile = info.st_ino
        image = next
        count += 1
    }

    func reset() {
        image = nil
        count = 0
    }

    func stop() {
        source?.cancel()
        source = nil
        path = nil
        lastFile = nil
        reset()
    }
}

/// Only the bundled probe understands this input channel. Other tools can
/// publish frames from the session shell without being given any input.
@MainActor
final class HostedProbe: NSObject, ObservableObject, NSToolbarDelegate {
    let frames = PublishedFrames()
    @Published private(set) var pid: pid_t? { didSet { updateToolbar() } }
    @Published private(set) var error = ""
    @Published var phrase = ""
    @Published private(set) var run: Task<Void, Never>? { didSet { updateToolbar() } }
    private weak var panel: NSPanel?
    private let checkID = NSToolbarItem.Identifier("MacBuildTools.runProbe")
    private var checkItem: NSToolbarItem?
    private weak var owner: DesktopWorkspace?
    private var child: Process?
    private var input: FileHandle?

    func installToolbar(on panel: NSPanel) {
        self.panel = panel
        let toolbar = NSToolbar(identifier: "MacBuildTools.probe")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        panel.toolbarStyle = .unified
        panel.toolbar = toolbar
        updateToolbar()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, checkID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == checkID else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = self
        item.action = #selector(toggleCheck)
        item.autovalidates = false
        item.isBordered = true
        checkItem = item
        updateToolbar()
        return item
    }

    private func updateToolbar() {
        panel?.subtitle = pid.map { "DesktopProbe.app · PID \($0)" } ?? "DesktopProbe.app"
        checkItem?.label = run == nil ? "Run Check" : "Stop Check"
        checkItem?.toolTip = checkItem?.label
        checkItem?.image = NSImage(systemSymbolName: run == nil ? "play.fill" : "stop.fill",
                                   accessibilityDescription: checkItem?.label)
        checkItem?.isEnabled = pid != nil
    }

    @objc func toggleCheck() {
        guard pid != nil else { return }
        if let run { run.cancel(); return }
        run = Task { @MainActor in
            defer { run = nil }
            for i in 1...3 {
                guard !Task.isCancelled else { return }
                phrase = "Test \(i)"
                send(phrase, confirm: false)
                try? await Task.sleep(for: .milliseconds(420))
                guard !Task.isCancelled else { return }
                send(phrase, confirm: true)
                try? await Task.sleep(for: .milliseconds(800))
            }
        }
    }

    func start(in desktop: DesktopWorkspace) {
        guard child == nil else { return }
        error = ""
        do {
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DesktopProbe.app")
            guard let app = Bundle(url: helper), app.bundleIdentifier == "com.alexcding.macbuildtools.probe",
                  let binary = app.executableURL else {
                throw Failure("DesktopProbe requires the packaged app. Build it with Scripts/package.sh.")
            }
            let process = Process()
            try desktop.prepare(process, in: desktop.workspace.project, args: [binary.path, "--mbt-offscreen"])
            let frame = desktop.workspace.root.appendingPathComponent("probe-\(UUID().uuidString).png")
            process.environment?["MBT_FRAME"] = frame.path
            let pipe = Pipe()
            process.standardInput = pipe
            process.terminationHandler = { [weak self] ended in
                Task { @MainActor in
                    guard let self, self.child === ended else { return }
                    self.error = "DesktopProbe stopped (exit \(ended.terminationStatus))."
                    self.stop()
                }
            }
            frames.watch(frame)
            try process.run()
            child = process
            pid = process.processIdentifier
            owner = desktop
            desktop.setProbePID(pid)
            input = pipe.fileHandleForWriting
        } catch {
            frames.stop()
            self.error = String(describing: error)
        }
    }

    func send(_ text: String, confirm: Bool) {
        guard let input, child?.isRunning == true else { return }
        do {
            var data = try JSONSerialization.data(withJSONObject: ["phrase": String(text.prefix(250)), "confirm": confirm])
            data.append(10)
            try input.write(contentsOf: data)
        } catch { self.error = error.localizedDescription }
    }

    func stop() {
        run?.cancel()
        try? input?.close()
        input = nil
        let running = child
        child = nil
        pid = nil
        owner?.setProbePID(nil)
        owner = nil
        if let running { terminateGroup(running) }
        frames.stop()
    }
}

struct ProbeWindow: View {
    let desktop: DesktopWorkspace
    let standalone: Bool
    @ObservedObject private var host: HostedProbe
    @ObservedObject private var frames: PublishedFrames
    @FocusState private var editing: Bool

    init(desktop: DesktopWorkspace, standalone: Bool = false) {
        self.standalone = standalone
        self.desktop = desktop
        host = desktop.probe
        frames = desktop.probe.frames
    }

    var body: some View {
        VStack(spacing: 0) {
            if !host.error.isEmpty {
                Text(host.error).padding()
                Button("Retry") { host.start(in: desktop) }
            } else if let image = frames.image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(440.0 / 238, contentMode: .fit)
                    .overlay {
                        GeometryReader { geometry in
                            let scale = geometry.size.width / 440
                            Color.clear.contentShape(Rectangle())
                                .frame(width: 380 * scale, height: 26 * scale)
                                .position(x: 220 * scale, y: 97 * scale)
                                .onTapGesture { editing = true }
                            TextField("Test phrase", text: $host.phrase)
                                .focused($editing)
                                .textFieldStyle(.plain)
                                .accessibilityLabel("Test phrase")
                                .font(.system(size: 13 * scale))
                                .padding(.horizontal, 5 * scale)
                                .frame(width: 380 * scale, height: 26 * scale)
                                .background(Color(nsColor: .textBackgroundColor))
                                .overlay(RoundedRectangle(cornerRadius: 5 * scale).strokeBorder(Color.accentColor, lineWidth: 2))
                                .opacity(editing ? 1 : 0.02)
                                .position(x: 220 * scale, y: 97 * scale)
                                .onSubmit { submit() }
                                .onChange(of: editing) { if !editing && host.run == nil { host.send(host.phrase, confirm: false) } }
                            Button { submit() } label: { Color.clear.contentShape(Rectangle()) }
                                .buttonStyle(.plain).accessibilityLabel("Confirm")
                                .frame(width: 110 * scale, height: 36 * scale)
                                .position(x: 79 * scale, y: 144 * scale)
                        }.disabled(host.run != nil)
                    }
            } else { ProgressView() }
            if !standalone {
                Divider()
                HStack {
                    if let pid = host.pid {
                        Text("DesktopProbe.app · PID \(String(pid))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(host.run == nil ? "Run check" : "Stop check") {
                        host.toggleCheck()
                    }.disabled(host.pid == nil)
                }.padding(10)
            }
        }
        .onAppear { host.start(in: desktop) }
        .onChange(of: host.run != nil) { if host.run != nil { editing = false } }
        .onDisappear { host.stop() }
    }

    private func submit() {
        editing = false
        host.send(host.phrase, confirm: true)
    }
}

struct AutomationWindow: View {
    let desktop: DesktopWorkspace
    @ObservedObject var frames: PublishedFrames
    @ObservedObject var console: Console
    let openShell: () -> Void
    @State private var error = ""

    var body: some View {
        VStack(spacing: 0) {
            if console.unitTest {
                HStack(spacing: 8) {
                    Image(systemName: "testtube.2").foregroundStyle(.secondary)
                    Text("ProbeFormTests.testConfirmation").font(.callout.monospaced())
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Test log", action: openShell).controlSize(.small)
                }.padding(.horizontal, 14).frame(height: 38)
                Divider()
            }
            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                if let image = frames.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .accessibilityLabel("Automation frame \(frames.count)")
                } else if console.unitTest {
                    if console.running {
                        ProgressView("Starting XCTest…").controlSize(.small)
                    } else {
                        Text(console.passed == nil ? "Test stopped" : String(console.text.prefix(300)))
                            .font(.callout).textSelection(.enabled).padding()
                    }
                } else {
                    VStack(spacing: 10) {
                        Label("Watch a test run", systemImage: "rectangle.on.rectangle").font(.headline)
                        Text("Run the AppKit unit test or publish a view from Shell using MacBuildToolsKit.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        HStack {
                            Button("Open Shell", action: openShell)
                            Button("Run demo") {
                                do {
                                    let p = Process()
                                    try desktop.prepare(p, in: desktop.workspace.project, args: [toolURL.path, "_offscreen"])
                                    console.start(p)
                                } catch { self.error = String(describing: error) }
                            }.disabled(console.running)
                        }
                        if !error.isEmpty { Text(error).foregroundStyle(.red) }
                    }.padding(20)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 8) {
                if console.running {
                    ProgressView().controlSize(.small)
                } else if let passed = console.passed {
                    Image(systemName: passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(passed ? Color.green : .red)
                }
                Text(console.status).fontWeight(.medium).lineLimit(1)
                if frames.count > 0 {
                    Text("· \(frames.count) frames").foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 4)
                if console.running {
                    Button("Stop") { console.cancel() }
                } else {
                    Button(console.unitTest ? "Run again" : "Run unit test") { desktop.runUnitTest() }
                        .buttonStyle(.borderedProminent)
                }
            }.padding(.horizontal, 14).frame(height: 44)
        }.background(Color(nsColor: .windowBackgroundColor))
    }
}
