import AppKit
import SwiftUI

extension NSWindow {
    @MainActor func showSession() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.unhide(nil)
        if isMiniaturized { deminiaturize(nil) }
        makeKeyAndOrderFront(nil)
        // The menu bar's menu is used from another app, and macOS turns down the milder request there.
        orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        // An app that was only in the menu bar can take the front once it is in the Dock.
        Task {
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(60))
                if NSApp.isActive { return }
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}

struct FullScreenButton: View {
    var isFullScreen = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(isFullScreen ? "Exit Full Screen" : "Enter Full Screen",
                  systemImage: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .labelStyle(.iconOnly).frame(minWidth: 18, minHeight: 18).contentShape(Rectangle())
        }.help("Toggle Full Screen (⌃⌘F)")
    }
}

// Native desktops have their own interactive viewer. Other jobs can publish
// images or filenames, which we show in one resizable window per job.
struct SessionWindowContent: View {
    let job: Activity
    @ObservedObject var monitor: ActivityMonitor
    let toggleFullScreen: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(job.kind.rawValue, systemImage: job.kind.icon).font(.headline)
                Text(job.project).lineLimit(1).truncationMode(.middle)
                Spacer()
                FullScreenButton(action: toggleFullScreen)
            }.padding(.horizontal, 16).frame(height: 46)
            ZStack {
                Color.black
                SessionPreview(job: job, content: monitor.content[job.id], large: true)
                    .environment(\.colorScheme, .dark)
            }
            HStack {
                Text(job.started, style: .timer).monospacedDigit()
                Spacer()
                if job.childPID != nil { UsageLabels(job: job) }
            }.padding(.horizontal, 16).frame(height: 44)
        }.frame(minWidth: 540, minHeight: 360)
    }
}

@MainActor
final class SessionWindows: NSObject, NSWindowDelegate {
    private var windows: [UUID: NSWindow] = [:]
    let monitor: ActivityMonitor

    init(monitor: ActivityMonitor) { self.monitor = monitor }

    func show(_ job: Activity) {
        guard monitor.jobs.contains(job) else { return }
        if job.hasViewer == true {
            monitor.desktop?.reveal(job.id)
            return
        }
        if let window = windows[job.id] { window.showSession(); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: SessionWindowContent(job: job, monitor: monitor) { [weak window] in
            window?.toggleViewerFullScreen()
        })
        window.title = "Mac Build Tools • \(job.project)"
        window.isReleasedWhenClosed = false
        window.configureViewer()
        window.delegate = self
        windows[job.id] = window
        monitor.windowIDs.insert(job.id)
        window.center()
        window.showSession()
    }

    func closeFinished() {
        let current = Set(monitor.jobs.map(\.id))
        for (id, window) in windows where !current.contains(id) { window.close() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key else { return }
        windows[id] = nil
        monitor.windowIDs.remove(id)
        monitor.releaseHidden()
    }
}
