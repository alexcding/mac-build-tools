import AppKit
import SwiftUI

@MainActor
final class ActivityMonitor: ObservableObject {
    weak var desktop: VirtualDesktop?
    @Published private(set) var jobs: [Activity] = []
    @Published private(set) var content: [UUID: CardContent] = [:]
    var windowIDs = Set<UUID>()
    var showingPreviews: Bool { visible || !windowIDs.isEmpty }
    private var requests: [UUID: Task<Void, Never>] = [:]
    @Published var visible = false {
        didSet {
            if visible { refresh() }
            else { releaseHidden() }
        }
    }

    func releaseHidden() {
        guard !visible else { return }
        for id in requests.keys where !windowIDs.contains(id) { requests.removeValue(forKey: id)?.cancel() }
        content = content.filter { windowIDs.contains($0.key) }
    }

    func refresh() {
        let current = Activity.current()
        if current != jobs { jobs = current }
        let ids = Set(jobs.map(\.id))
        for id in requests.keys where !ids.contains(id) { requests.removeValue(forKey: id)?.cancel() }
        for id in content.keys where !ids.contains(id) { content.removeValue(forKey: id) }
        for job in jobs where requests[job.id] == nil && (visible || windowIDs.contains(job.id)) {
            if job.kind == .guest { continue }
            if let frame = desktop?.preview(for: job.id) {
                content[job.id] = .image(frame)
                continue
            }
            requests[job.id] = Task { [weak self] in
                let next = await Task.detached(priority: .utility) { CardContent.load(job) }.value
                guard let self, !Task.isCancelled, self.visible || self.windowIDs.contains(job.id) else { return }
                self.requests[job.id] = nil
                if self.content[job.id] != next { self.content[job.id] = next }
            }
        }
    }
}

struct ActivityMenu: View {
    let jobs: [Activity]
    let content: [UUID: CardContent]
    let select: (Activity) -> Void
    let open: () -> Void
    var desktop: VirtualDesktop? = nil
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "shippingbox.fill").foregroundStyle(.tint).font(.title3)
                Text("Mac Build Tools").font(.headline)
                Spacer()
                if !jobs.isEmpty {
                    let running = jobs.filter { $0.suspended != true }.count
                    Circle().fill(running > 0 ? Color.green : .secondary).frame(width: 7, height: 7)
                    Text("\(running) running").font(.callout).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 16).frame(height: 46)
            Divider()
            if jobs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "shippingbox").font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                    Text("No active containers").font(.headline)
                    Text("Start a command or test to see it here.").font(.callout).foregroundStyle(.secondary)
                }.frame(height: 136)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(jobs) { job in
                            Button { select(job) } label: {
                                HStack(spacing: 12) {
                                    SessionPreview(job: job, content: content[job.id], large: false)
                                        .frame(width: 132, height: 82)
                                        .background(.quaternary, in: .rect(cornerRadius: 7))
                                        .clipShape(.rect(cornerRadius: 7))
                                    metadata(job)
                                    Image(systemName: "arrow.up.right.square").font(.caption).foregroundStyle(.tertiary)
                                }.padding(10).frame(height: 102)
                                    .background(.background.opacity(0.6), in: .rect(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.08)))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityHint("Open in window")
                        }
                    }.padding(10)
                }.frame(height: CGFloat(min(3, jobs.count) * 110 + 12))
            }
            if let desktop, desktop.hasCanvas {
                Divider()
                HStack {
                    Text("Resolution").foregroundStyle(.secondary)
                    Spacer()
                    ViewerControls(desktop: desktop, dismiss: dismiss)
                }.padding(.horizontal, 16).frame(height: 40)
            }
            Divider()
            HStack {
                Button(action: open) {
                    Label(desktop?.background == true ? "Show Preview" : "Open Mac Build Tools", systemImage: "macwindow")
                }.buttonStyle(.plain)
                Spacer()
                Button("Isolated Mac") { dismiss(); launchIsolatedMac() }.buttonStyle(.plain)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).frame(height: 42)
        }.frame(width: 404)
    }

    private func metadata(_ job: Activity) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(job.project).font(.headline).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 5) {
                Label(job.kind.rawValue, systemImage: job.kind.icon).lineLimit(1)
                Text("·")
                Text(job.started, style: .timer).monospacedDigit().fixedSize()
            }.font(.caption).foregroundStyle(.secondary)
            if job.childPID != nil || job.kind == .desktop {
                UsageLabels(job: job, compact: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SessionPreview: View {
    let job: Activity
    let content: CardContent?
    let large: Bool

    var body: some View {
        if job.suspended == true {
            Label("Suspended", systemImage: "moon.zzz").foregroundStyle(.secondary)
        } else if job.kind == .guest {
            Label("Open Mac", systemImage: "macwindow").foregroundStyle(.secondary)
        } else {
            preview
        }
    }

    @ViewBuilder private var preview: some View {
        switch content {
        case .files(let names):
            if names.isEmpty {
                Label("Empty folder", systemImage: "folder").font(.caption).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: large ? 10 : 3) {
                    ForEach(names, id: \.self) { name in
                        Text(name).lineLimit(1).truncationMode(.middle)
                    }
                }.font(.system(size: large ? 14 : 10, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        case .image(let data):
            if let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel("\(job.project) preview")
            } else { Text("Invalid frame").font(.caption) }
        case .unavailable(let reason):
            VStack(spacing: 5) {
                Image(systemName: "display.trianglebadge.exclamationmark")
                Text(large ? reason : "No preview").font(.callout).multilineTextAlignment(.center)
            }.foregroundStyle(.secondary).padding(6).help(reason)
        case nil:
            ProgressView().controlSize(.small)
        }
    }
}

private struct MenuRoot: View {
    @ObservedObject var monitor: ActivityMonitor
    @ObservedObject var runner: NetworkRunner
    let select: (Activity) -> Void
    let dismiss: () -> Void
    let open: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            if runner.active {
                HStack {
                    Label(runner.stopping ? "Stopping…" : "Test sharing on", systemImage: "network")
                        .font(.headline)
                    Spacer()
                    let busy = runner.clients.filter { $0.state != "Ready" }.count
                    if busy > 0 { Text("\(busy) in progress").foregroundStyle(.secondary) }
                    Button("Stop sharing") { runner.stop() }.disabled(runner.stopping)
                }.padding(14).frame(width: 404)
                Divider()
            }
            ActivityMenu(jobs: monitor.visible ? monitor.jobs : [], content: monitor.content, select: select, open: open,
                         desktop: monitor.desktop, dismiss: dismiss)
        }
    }
}

@MainActor
final class MenuBar: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let monitor = ActivityMonitor()
    private lazy var windows = SessionWindows(monitor: monitor)
    private var clock: Task<Void, Never>?

    private let runner: NetworkRunner

    init(desktop: VirtualDesktop, runner: NetworkRunner = NetworkRunner(), open: @escaping () -> Void) {
        self.runner = runner
        super.init()
        monitor.desktop = desktop
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: "Mac Build Tools")
            button.image?.isTemplate = true
            button.setAccessibilityLabel("Mac Build Tools")
            button.imagePosition = .imageLeading
            button.action = #selector(toggle)
            button.target = self
        }
        let host = NSHostingController(rootView: MenuRoot(monitor: monitor, runner: runner, select: { [weak self] job in
            self?.windows.show(job)
            self?.popover.performClose(nil)
        }, dismiss: { [weak self] in self?.popover.performClose(nil) }) { [weak self] in
            self?.popover.performClose(nil)
            open()
        })
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        popover.delegate = self
        clock = Task { [weak self] in
            while self != nil, !Task.isCancelled {
                self?.monitor.refresh()
                self?.windows.closeFinished()
                self?.updateCount()
                try? await Task.sleep(for: .seconds(self?.monitor.showingPreviews == true ? 1 : 2))
            }
        }
    }

    private func updateCount() {
        let count = monitor.jobs.count + runner.clients.filter { $0.state != "Ready" }.count
        item.button?.title = count == 0 ? "" : " \(count)"
        let title = runner.active ? "Mac Build Tools · Test sharing on" : "Mac Build Tools"
        item.button?.toolTip = count == 0 ? title : "\(title) · \(count) running"
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        monitor.visible = true
        updateCount()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        monitor.visible = false
    }
}
