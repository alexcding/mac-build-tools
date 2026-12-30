import AppKit
import SwiftUI

@MainActor
final class Console: ObservableObject {
    @Published var running = false
    @Published var text = ""
    @Published var status = "Idle"
    @Published var passed: Bool?
    @Published private(set) var unitTest = false
    var pid: pid_t? { process?.processIdentifier }
    private var process: Process?
    private var stopping = false

    func start(_ args: [String], cwd: URL?) {
        guard process == nil else { return }
        let p = Process()
        p.executableURL = toolURL
        p.arguments = args
        p.currentDirectoryURL = cwd
        start(p)
    }

    func start(_ p: Process, unitTest: Bool = false) {
        guard process == nil else { return }
        self.unitTest = unitTest
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        passed = nil
        stopping = false
        text = ""
        do {
            try launchCommand(p)
        } catch {
            text = error.localizedDescription
            status = "Couldn’t start"
            passed = false
            return
        }
        running = true
        status = "Running"
        process = p
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                let message = String(decoding: data, as: UTF8.self)
                // A noisy command must not queue unbounded output on the UI thread.
                DispatchQueue.main.sync {
                    self.text += message
                    if self.text.utf8.count > 48000 { self.text = String(self.text.suffix(30000)) }
                }
            }
            p.waitUntilExit()
            let success = p.terminationReason == .exit && p.terminationStatus == 0
            DispatchQueue.main.async {
                self.running = false
                self.process = nil
                if self.stopping {
                    self.status = "Stopped"
                    self.passed = nil
                } else if unitTest {
                    // An empty XCTest selection can still return exit status zero.
                    let verified = success && Self.confirmedTest(self.text)
                    self.status = verified ? "1 test passed" : (success ? "Test unconfirmed" : "Test failed")
                    self.passed = verified
                    report("ProbeFormTests.testConfirmation · \(self.status)")
                } else {
                    self.status = success ? "Completed" : "Exit \(p.terminationStatus)"
                    self.passed = success
                }
            }
        }
    }

    static func confirmedTest(_ output: String) -> Bool {
        output.contains("ProbeFormTests testConfirmation]' passed") &&
            output.contains("Executed 1 test, with 0 failures")
    }

    func unitTestFailedToStart(_ reason: String) {
        guard process == nil else { return }
        unitTest = true
        text = reason
        status = "Couldn’t start"
        passed = false
    }

    func shutdown() {
        guard let process else { return }
        stopping = true
        terminateGroup(process)
    }

    func cancel() {
        guard let p = process else { return }
        stopping = true
        status = "Stopping"
        stop(p)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if self?.process === p && p.isRunning { stop(p, signal: SIGKILL) }
        }
    }
}

private enum Mode: String, CaseIterable {
    case local = "Command", demo = "Input demo", runner = "Test runner"
    var icon: String {
        switch self {
        case .local: "terminal"
        case .demo: "cursorarrow.click"
        case .runner: "network"
        }
    }
}

struct Dashboard: View {
    var openDisplay: () -> Void = {}
    @ObservedObject var runner = NetworkRunner()
    @StateObject private var console = Console()
    @State private var mode: Mode = .local
    @State private var folder: URL?
    @State private var command = "whoami; pwd; command -v swift cargo bun node"
    @State private var paths = ""
    @State private var frame: NSImage?

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "shippingbox.fill").font(.system(size: 30)).foregroundStyle(.tint)
                Text("TestRelay").font(.headline).padding(.bottom, 19)
                ForEach(Mode.allCases, id: \.self) { item in
                    Button {
                        mode = item
                        frame = nil
                        console.text = ""
                        console.status = "Idle"
                        console.passed = nil
                    } label: {
                        Label(item.rawValue, systemImage: item.icon)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(mode == item ? Color.accentColor.opacity(0.15) : .clear, in: .rect(cornerRadius: 8))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(console.running)
                }
                Spacer()
                Button(action: openDisplay) {
                    Label("Virtual desktop", systemImage: "display.2")
                }.help("Open a workspace inside a window without creating another monitor")
                Label(NSUserName(), systemImage: "person.crop.circle").foregroundStyle(.secondary)
            }.padding(18).frame(width: 188).background(.regularMaterial)
            Divider()
            if mode == .runner {
                RunnerPanel(runner: runner)
            } else {
                commandPanel
            }
        }.frame(minWidth: 790, minHeight: 580).background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            console.cancel()
        }
    }

    private var commandPanel: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(mode == .local ? "Disposable workspace" : "Offscreen AppKit test").font(.title2.bold())
            if mode == .local {
                Text("Run as \(NSUserName()) with a temporary home. TestRelay deletes the copy when the command ends.")
                    .fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                    GridRow {
                        Text("Project root").foregroundStyle(.secondary)
                        HStack {
                            Text(folder?.path ?? "Select a folder").lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Choose…") { chooseFolder() }
                        }
                    }
                    GridRow {
                        Text("Shell command").foregroundStyle(.secondary)
                        TextField("Command", text: $command)
                    }
                    GridRow {
                        Text("Also copy").foregroundStyle(.secondary)
                        TextField("Optional home paths, e.g. .config/mytool, .editorconfig", text: $paths)
                    }
                }.textFieldStyle(.roundedBorder).disabled(console.running)
                VStack(alignment: .leading, spacing: 7) {
                    Label("Copied · Project, user apps and common CLI executables", systemImage: "doc.on.doc")
                    Label("Shared · Global apps, installed runtimes, desktop and input", systemImage: "display")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                Text("Direct writes are limited to the copy. Apps opened through macOS and system services can still change your Mac. Use trusted commands only.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The test edits a field and presses a button in a detached view. Its orange pointer and text focus stay inside that view. This works with TestRelayKit test code only.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Circle().fill(console.running ? Color.orange : console.passed.map { $0 ? Color.green : .red } ?? .secondary)
                    .frame(width: 8, height: 8)
                Text(console.status).fontWeight(.medium)
                Spacer()
                if console.running { Button("Stop") { console.cancel() } }
                else {
                    Button(mode == .local ? "Run command" : "Run demo") { run() }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.return)
                        .disabled(mode == .local && (folder == nil || command.isEmpty))
                }
            }
            if mode == .demo || frame != nil {
                ZStack {
                    Color.black.opacity(0.08)
                    if let frame {
                        Image(nsImage: frame).resizable().scaledToFit()
                    } else {
                        Label("Test view", systemImage: "cursorarrow.click").foregroundStyle(.secondary)
                    }
                }.frame(height: mode == .demo ? 255 : 112).clipShape(.rect(cornerRadius: 10))
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(console.text.isEmpty ? "Output will appear here." : console.text)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(console.text.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    Color.clear.frame(height: 1).id("end")
                }.onChange(of: console.text) { proxy.scrollTo("end") }
            }.background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        }.padding(24)
        .task(id: console.running) {
            guard console.running, let pid = console.pid else { return }
            while !Task.isCancelled {
                let data = await Task.detached(priority: .utility) {
                    guard let item = Activity.current().first(where: { $0.pid == pid }),
                          case let .image(data) = CardContent.load(item) else { return Data?.none }
                    return data
                }.value
                guard !Task.isCancelled, console.pid == pid else { return }
                if let data { frame = NSImage(data: data) }
                try? await Task.sleep(for: .milliseconds(mode == .demo ? 150 : 600))
            }
        }
    }

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.prompt = "Choose root"
        if picker.runModal() == .OK { folder = picker.url }
    }

    private func run() {
        frame = nil
        if mode == .demo { console.start(["demo"], cwd: nil); return }
        let extra = paths.split(separator: ",").flatMap { ["--copy-home", $0.trimmingCharacters(in: .whitespaces)] }
        console.start(["run"] + extra + ["--", "/bin/sh", "-c", command], cwd: folder)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var window: NSWindow?
    private var menuBar: MenuBar?
    private let runner = NetworkRunner()
    var menuOnly = false
    var previewOnly = false
    var unitPreview = false
    var isolated = false
    var guestBase: URL?
    var background = false
    var extended = false
    var checkDisplay = false
    var script: DesktopScript?
    private lazy var desktop = VirtualDesktop(guest: isolated ? IsolatedMac() : nil, background: background)
    let resolutionMenu = NSMenu(title: "Resolution")

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === resolutionMenu {
            for item in menu.items {
                item.state = desktop.resolution.rawValue == item.tag ? .on : .off
            }
        } else {
            menu.item(withTitle: "Resolution")?.isEnabled = desktop.hasCanvas && desktop.isKeyViewer
        }
    }

    @objc func chooseResolution(_ sender: NSMenuItem) {
        if let resolution = ViewerResolution(rawValue: sender.tag) {
            desktop.resolution = resolution
        }
    }

    @objc func toggleViewer() {
        if desktop.isKeyViewer { desktop.toggleFullScreen() }
        else { NSApp.keyWindow?.toggleViewerFullScreen() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if checkDisplay { desktop.check(script); return }
        if isolated {
            desktop.open()
            if let guestBase { desktop.guest?.start(base: guestBase) }
            return
        }
        if background {
            if !extended { menuBar = MenuBar(desktop: desktop) { [weak self] in self?.desktop.open() } }
            desktop.open(extended: extended)
            return
        }
        menuBar = MenuBar(desktop: desktop, runner: runner) { [weak self] in self?.showDashboard() }
        if previewOnly {
            desktop.open(extended: extended, unitPreview: unitPreview)
        } else if !menuOnly { showDashboard() }
    }

    func showDashboard() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        makeDashboard().makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeDashboard() -> NSWindow {
        let view = Dashboard(openDisplay: { [weak self] in self?.desktop.open() }, runner: runner)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "TestRelay"
        window.setContentSize(NSSize(width: 850, height: 620))
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        return window
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if background && !extended { desktop.open(); return true }
        if !flag && !unitPreview && !isolated && !background { showDashboard() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let guest = desktop.guest, guest.busy else { return .terminateNow }
        Task {
            await guest.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        runner.stop()
        desktop.end()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { unitPreview || isolated || (background && extended) }
}

@MainActor
func launchApp(menuOnly: Bool = false, previewOnly: Bool = false, unitPreview: Bool = false, isolated: Bool = false, guestBase: URL? = nil, extended: Bool = false, background: Bool = false, checkDisplay: Bool = false, script: DesktopScript? = nil) {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    delegate.menuOnly = menuOnly
    delegate.previewOnly = previewOnly
    delegate.unitPreview = unitPreview
    delegate.isolated = isolated
    delegate.guestBase = guestBase
    delegate.background = background
    delegate.extended = extended
    delegate.checkDisplay = checkDisplay
    delegate.script = script
    app.delegate = delegate
    app.setActivationPolicy(menuOnly || checkDisplay || unitPreview || isolated || background ? .accessory : .regular)
    let menu = NSMenu()
    let main = menu.addItem(withTitle: "TestRelay", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    submenu.addItem(withTitle: "Quit TestRelay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    main.submenu = submenu
    let editing = menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "")
    let edit = NSMenu(title: "Edit")
    for (name, key) in [("Cut", "x"), ("Copy", "c"), ("Paste", "v"), ("Select All", "a")] {
        edit.addItem(withTitle: name, action: NSSelectorFromString(key == "a" ? "selectAll:" : name.lowercased() + ":"), keyEquivalent: key)
    }
    editing.submenu = edit
    let view = menu.addItem(withTitle: "View", action: nil, keyEquivalent: "")
    let viewMenu = NSMenu(title: "View")
    viewMenu.delegate = delegate
    viewMenu.autoenablesItems = false
    delegate.resolutionMenu.delegate = delegate
    for resolution in ViewerResolution.allCases {
        let option = delegate.resolutionMenu.addItem(withTitle: resolution.title,
            action: #selector(AppDelegate.chooseResolution(_:)), keyEquivalent: "")
        option.tag = resolution.rawValue
        option.target = delegate
    }
    viewMenu.addItem(withTitle: "Resolution", action: nil, keyEquivalent: "").submenu = delegate.resolutionMenu
    let fullScreen = viewMenu.addItem(withTitle: "Toggle Full Screen",
        action: #selector(AppDelegate.toggleViewer), keyEquivalent: "f")
    fullScreen.target = delegate
    fullScreen.keyEquivalentModifierMask = [.control, .command]
    view.submenu = viewMenu
    app.mainMenu = menu
    withExtendedLifetime(delegate) { app.run() }
}
