import AppKit
import SwiftUI

@MainActor
final class ActivityMonitor: ObservableObject {
    weak var desktop: VirtualDesktop?
    @Published private(set) var jobs: [Activity] = []
    @Published private(set) var content: [UUID: CardContent] = [:]
    var windowIDs = Set<UUID>()
    var showingPreviews: Bool { !windowIDs.isEmpty }
    private var requests: [UUID: Task<Void, Never>] = [:]
    func releaseHidden() {
        for id in requests.keys where !windowIDs.contains(id) { requests.removeValue(forKey: id)?.cancel() }
        content = content.filter { windowIDs.contains($0.key) }
    }

    func refresh() {
        let current = Activity.current()
        if current != jobs { jobs = current }
        let ids = Set(jobs.map(\.id))
        for id in requests.keys where !ids.contains(id) { requests.removeValue(forKey: id)?.cancel() }
        for id in content.keys where !ids.contains(id) { content.removeValue(forKey: id) }
        for job in jobs where requests[job.id] == nil && windowIDs.contains(job.id) {
            if job.kind == .guest { continue }
            if let frame = desktop?.preview(for: job.id) {
                content[job.id] = .image(frame)
                continue
            }
            requests[job.id] = Task { [weak self] in
                let next = await Task.detached(priority: .utility) { CardContent.load(job) }.value
                guard let self, !Task.isCancelled, self.windowIDs.contains(job.id) else { return }
                self.requests[job.id] = nil
                if self.content[job.id] != next { self.content[job.id] = next }
            }
        }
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

/// A menu item that runs a closure.
private final class ActionItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, symbol: String? = nil, key: String = "", on: Bool = false, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(choose), keyEquivalent: key)
        target = self
        state = on ? .on : .off
        isEnabled = enabled
        image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func choose() { run() }
}

@MainActor
final class MenuBar: NSObject, NSMenuDelegate {
    /// What the app's window shows too.
    struct Sources {
        let projects: RemoteProjects, macs: PairedMacs, store: RunStore, cache: BuildCacheMonitor
    }
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let monitor = ActivityMonitor()
    private(set) lazy var windows = SessionWindows(monitor: monitor)
    private var clock: Task<Void, Never>?
    private let desktop: VirtualDesktop
    private let runner: NetworkRunner
    private let sent: Sources?
    private let running: () -> [TestRun]
    private let show: (Dashboard.Page?) -> Void
    private let open: () -> Void

    /// show opens a page of the window, or with none the one it starts on.
    init(desktop: VirtualDesktop, runner: NetworkRunner = NetworkRunner(), sent: Sources? = nil,
         running: @escaping () -> [TestRun] = { TestRun.load().filter(\.alive) },
         show: @escaping (Dashboard.Page?) -> Void = { _ in }, open: @escaping () -> Void) {
        self.desktop = desktop; self.runner = runner; self.sent = sent
        self.running = running; self.show = show; self.open = open
        super.init()
        monitor.desktop = desktop
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: "Mac Build Tools")
            button.image?.isTemplate = true
            button.setAccessibilityLabel("Mac Build Tools")
            button.imagePosition = .imageLeading
        }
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

    func menuNeedsUpdate(_ menu: NSMenu) {
        monitor.refresh()
        menu.removeAllItems()
        if let sent {
            // What is read here shows the next time the menu opens.
            sent.macs.refresh()
            sent.projects.refresh()
            sent.cache.refresh()
            macs(sent)
        }
        if !monitor.jobs.isEmpty {
            section("Running here")
            for job in monitor.jobs {
                let item = ActionItem(job.project, symbol: job.kind.icon) { [weak self] in
                    if job.kind == .guest && job.pid == getpid() { self?.open() } else { self?.windows.show(job) }
                }
                describe(item, job.suspended == true ? "Suspended" : job.kind.rawValue)
                menu.addItem(item)
            }
        }
        if desktop.hasCanvas {
            section("Desktop")
            let sizes = NSMenu()
            for size in ViewerResolution.allCases {
                sizes.addItem(ActionItem(size.title, on: desktop.resolution == size) { [desktop] in desktop.resolution = size })
            }
            add("Resolution", sizes)
            menu.addItem(ActionItem(desktop.isFullScreen ? "Exit Full Screen" : "Enter Full Screen") { [desktop] in desktop.toggleFullScreen() })
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(ActionItem(desktop.background ? "Show Preview" : "Open Mac Build Tools", open))
        menu.addItem(ActionItem("Quit", key: "q") { NSApp.terminate(nil) })
    }

    private func section(_ title: String) {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(.sectionHeader(title: title))
    }

    private func add(_ title: String, _ submenu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        submenu.autoenablesItems = false
        item.submenu = submenu
        menu.addItem(item)
    }

    private func describe(_ item: NSMenuItem, _ text: String) {
        if #available(macOS 14.4, *) { item.subtitle = text } else { item.title += " · " + text }
    }

    private func custom(_ title: String, _ view: NSView) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.view = view
        menu.addItem(item)
    }

    /// Each Mac with what is on it, as in the window's sidebar.
    private func macs(_ sent: Sources) {
        let projects = sent.projects, servers = sent.macs.macs, running = running()
        for mac in servers {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            custom(mac.id, MacHeading(mac.id, symbol: "macmini", detail: sent.macs.status(mac, running: running)))
            let mine = projects.projects.filter { projects.server($0, sent.macs) == mac.id }
            for project in mine { custom(project.name, row(project, projects, mac.id, running)) }
            for run in projects.others(running, on: mac.id, beside: mine) { custom(run.scheme, row(run)) }
            if mine.isEmpty { menu.addItem(ActionItem("Add a Project…") { [show] in show(.mac(mac.id, .projects)) }) }
        }
        if servers.isEmpty { menu.addItem(ActionItem("Add a Mac to Run Projects…") { [show] in show(.here(.projects)) }) }
        menu.addItem(.separator())
        let busy = runner.clients.filter { $0.state != "Ready" }.count
        custom("This Mac", MacHeading("This Mac", symbol: "laptopcomputer",
                                      detail: !runner.active ? "Not accepting work" : busy > 0 ? "Working for \(busy) Mac\(busy == 1 ? "" : "s")" : "Accepting work"))
        if runner.active { menu.addItem(ActionItem(runner.stopping ? "Stopping…" : "Stop Accepting Work", enabled: !runner.stopping) { [runner] in runner.stop() }) }
        let cache = ActionItem("Build Cache") { [show] in show(.here(.cache)) }
        if sent.cache.usage.bytes > 0 { cache.badge = NSMenuItemBadge(string: short(sent.cache.usage.bytes)) }
        menu.addItem(cache)
    }

    private func row(_ project: RemoteProject, _ projects: RemoteProjects, _ server: String, _ running: [TestRun]) -> ProjectRow {
        let place = projects.place(project)
        let branch = projects.choices[project.path]?.places.first { $0.path == place }?.branch ?? "Main checkout"
        let run = running.first { $0.host == server && $0.path == place }, problem = projects.problems[project.id]
        let row = ProjectRow(name: project.name, detail: run?.summary(alive: true) ?? problem ?? branch, failed: run == nil && problem != nil)
        if let run {
            manage(run, in: row)
        } else {
            let ready = !projects.waits(project, running)
            row.add("play.fill", "Run on \(server)", enabled: ready) { [runner] in projects.start(project, action: .run, server: server, runner: runner, shows: true) }
            row.add("checkmark", "Test on \(server)", enabled: ready) { [runner] in projects.start(project, action: .test, server: server, runner: runner, shows: true) }
        }
        return row
    }

    private func row(_ run: TestRun) -> ProjectRow {
        let row = ProjectRow(name: run.scheme, detail: "\(run.branch) · \(run.summary(alive: true))", failed: false)
        manage(run, in: row)
        return row
    }

    private func manage(_ run: TestRun, in row: ProjectRow) {
        row.add("macwindow", run.isApp ? "Show Window" : "Show Test") { [show] in show(.run(run.id)) }
        row.add("stop.fill", "Stop") { [runner] in run.stop(runner) }
    }
}

/// A Mac's name over what is on it, with how it is doing.
private final class MacHeading: NSView {
    init(_ name: String, symbol: String, detail: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        autoresizingMask = .width
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        let title = label(name, .systemFont(ofSize: 12, weight: .semibold), .secondaryLabelColor), text = label(detail, .systemFont(ofSize: 12), .secondaryLabelColor)
        text.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [icon, title, text] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 320), heightAnchor.constraint(equalToConstant: 28),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15), icon.centerYAnchor.constraint(equalTo: centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7), title.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), text.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor private func label(_ text: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = font
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return label
}

/// A project in the menu, on one line with what can be done to it.
final class ProjectRow: NSView {
    private let buttons = NSStackView()
    var titles: [String] { buttons.arrangedSubviews.compactMap(\.toolTip) }

    init(name: String, detail: String, failed: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 34))
        autoresizingMask = .width
        let title = label(name, .systemFont(ofSize: 13, weight: .medium), .labelColor), text = label(detail, .systemFont(ofSize: 12), failed ? .systemRed : .secondaryLabelColor)
        text.toolTip = detail
        // The branch gives way before the name.
        title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        title.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.spacing = 6
        buttons.setHuggingPriority(.required, for: .horizontal)
        for view in [title, text, buttons] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            // The menu makes a view as narrow as what is in it.
            widthAnchor.constraint(greaterThanOrEqualToConstant: 320), heightAnchor.constraint(equalToConstant: 34),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15), title.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 8), text.centerYAnchor.constraint(equalTo: centerYAnchor),
            buttons.leadingAnchor.constraint(equalTo: text.trailingAnchor, constant: 12),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), buttons.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func add(_ symbol: String, _ title: String, enabled: Bool = true, _ run: @escaping () -> Void) {
        let button = RowButton(symbol, title) { [weak self] in
            // The menu closes first, so what the button opens is not under it.
            self?.enclosingMenuItem?.menu?.cancelTracking()
            DispatchQueue.main.async { run() }
        }
        button.isEnabled = enabled
        buttons.addArrangedSubview(button)
    }
}

/// A small square button with a symbol.
private final class RowButton: NSButton {
    private let run: () -> Void
    private var over = false { didSet { needsDisplay = true } }

    init(_ symbol: String, _ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?.withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        isBordered = false
        imagePosition = .imageOnly
        toolTip = title
        setAccessibilityLabel(title)
        target = self
        action = #selector(press)
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 28).isActive = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func press() { run() }
    // Its frame is the button, with no room for a bezel's shadow.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override func mouseEntered(with event: NSEvent) { over = true }
    override func mouseExited(with event: NSEvent) { over = false }

    override func draw(_ dirtyRect: NSRect) {
        let lit = isEnabled && (over || isHighlighted)
        (lit ? NSColor.controlAccentColor : .quaternaryLabelColor).withAlphaComponent(lit ? (isHighlighted ? 0.8 : 1) : 0.1).setFill()
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 14, y: bounds.midY - 14, width: 28, height: 28), xRadius: 7, yRadius: 7).fill()
        contentTintColor = lit ? .white : isEnabled ? .labelColor : .tertiaryLabelColor
        super.draw(dirtyRect)
    }
}
