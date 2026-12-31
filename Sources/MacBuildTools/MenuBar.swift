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
        let macs: PairedMacs, store: RunStore, cache: BuildCacheMonitor
    }
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let monitor = ActivityMonitor()
    /// The app's own menu, which also has this, is not there without a window.
    var updates: (() -> Void)?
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
        let title = runner.active ? "Mac Build Tools · Accepting work" : "Mac Build Tools"
        item.button?.toolTip = count == 0 ? title : "\(title) · \(count) running"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        monitor.refresh()
        menu.removeAllItems()
        if let sent {
            // What is read here shows the next time the menu opens.
            sent.macs.refresh()
            sent.store.refresh()
            work(sent)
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
        menu.addItem(ActionItem(desktop.background ? "Show Preview" : "Open Window", open))
        if sent != nil { menu.addItem(ActionItem("Settings…", key: ",") { [show] in show(.settings) }) }
        if let updates { menu.addItem(ActionItem("Check for Updates…", updates)) }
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

    /// The switch and what it does, then each project with what to do about it.
    private func work(_ sent: Sources) {
        let macs = sent.macs
        guard let used = macs.used else {
            if runner.active {
                let running = running().filter { $0.sender != nil }
                menu.addItem(ActionItem(running.isEmpty ? "Accepting Work" : "Working for " + Set(running.compactMap { $0.sender?.name }).sorted().formatted(), symbol: "macmini") { [show] in show(.home) })
                received(running)
            } else {
                menu.addItem(ActionItem("Add a Mac…", symbol: "plus") { [show] in show(.home) })
            }
            return
        }
        custom("Use \(used.id)", UseItem(name: used.id, detail: macs.kinds, on: macs.on, enabled: !macs.changing, choose: { [weak self] in self?.choose(sent) }) { macs.use($0 ? used.id : nil) })
        if !macs.problem.isEmpty { custom(macs.problem, NoteItem(macs.problem)) }
        let projects = SentProject.list(macs, sent.store)
        if !projects.isEmpty { menu.addItem(.separator()) }
        for project in projects {
            let row = row(project.name, project.line(), project.run, live: project.live, page: .project(project.id))
            row.add("ellipsis", "More") { [weak self] in self?.more(project, macs) }
            custom(project.name, row)
        }
        let running = running().filter { $0.sender != nil }
        if !running.isEmpty { menu.addItem(.separator()) }
        received(running)
    }

    private func received(_ runs: [TestRun]) {
        for run in runs { custom(run.scheme, row(run.scheme, "\(run.origin), \(run.summary(alive: true).lowercased())", run, live: true, page: .run(run.id))) }
    }

    private func row(_ name: String, _ line: String, _ run: TestRun?, live: Bool, page: Dashboard.Page) -> ProjectRow {
        let row = ProjectRow(name: name, detail: line, symbol: run?.symbol(alive: live) ?? "folder", color: run.map { NSColor($0.color(alive: live)) } ?? .secondaryLabelColor) { [show] in show(page) }
        if live { row.add("Show", prominent: run?.isApp == true) { [show] in show(page) } }
        else if run?.outcome(alive: false) == .failed { row.add("See Why", prominent: false) { [show] in show(page) } }
        return row
    }

    /// A second menu, as one inside a view of the first cannot open.
    private func pop(_ items: [NSMenuItem]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        items.forEach(menu.addItem)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private func choose(_ sent: Sources) { pop(choices(sent.macs)) }

    func choices(_ macs: PairedMacs) -> [NSMenuItem] {
        guard let used = macs.used else { return [] }
        func kind(_ title: String, _ key: String, _ on: Bool) -> ActionItem {
            ActionItem(title, on: macs.on && on) { if macs.on { macs.allow(key, !on) } else { macs.use(used.id, only: key) } }
        }
        return macs.macs.map { mac in ActionItem(mac.id, on: mac.id == used.id) { if mac.id != used.id || !macs.on { macs.use(mac.id) } } }
            + [.separator(), kind("Tests", "tests", macs.work.tests), kind("Apps", "apps", macs.work.apps)]
    }

    private func more(_ project: SentProject, _ macs: PairedMacs) { pop(options(project, macs)) }

    func options(_ project: SentProject, _ macs: PairedMacs) -> [NSMenuItem] {
        let name = macs.used?.id ?? "the other Mac"
        var items: [NSMenuItem] = []
        for run in project.going { items.append(ActionItem(project.going.count > 1 ? "Stop \(run.isApp ? "App" : "Tests"), \(run.branch)" : "Stop") { [runner] in run.stop(runner) }) }
        if !project.live, let run = project.run, run.again != nil { items.append(ActionItem(run.isApp ? "Open Again" : "Test Again") { macs.again(run) }) }
        if !items.isEmpty { items.append(.separator()) }
        items.append(ActionItem("Run tests on \(name)", on: project.tests) { macs.allow("tests", !project.tests, project: project.id) })
        items.append(ActionItem("Open apps on \(name)", on: project.apps) { macs.allow("apps", !project.apps, project: project.id) })
        return items
    }
}

@MainActor private func label(_ text: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = font
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return label
}

/// Lets the menu close before something else opens.
@MainActor private func after(_ view: NSView?, _ run: @escaping () -> Void) {
    view?.enclosingMenuItem?.menu?.cancelTracking()
    DispatchQueue.main.async { run() }
}

private let menuWidth = 264.0

@MainActor private func sized(_ view: NSView, _ height: CGFloat, _ parts: [NSView]) {
    view.frame = NSRect(x: 0, y: 0, width: menuWidth, height: height)
    view.autoresizingMask = .width
    for part in parts { part.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(part) }
    // The menu makes a view as narrow as what is in it.
    NSLayoutConstraint.activate([view.widthAnchor.constraint(greaterThanOrEqualToConstant: menuWidth), view.heightAnchor.constraint(equalToConstant: height)])
}

@MainActor private func symbol(_ name: String, _ color: NSColor) -> NSImageView {
    let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
    view.contentTintColor = color
    view.symbolConfiguration = .init(pointSize: 14, weight: .regular)
    return view
}

/// A menu's window is never the key one, where the system draws its own switch gray although it is on.
final class MenuSwitch: NSButton {
    init() {
        super.init(frame: .zero)
        setButtonType(.toggle)
        title = ""
        isBordered = false
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        widthAnchor.constraint(equalToConstant: 38).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func draw(_ dirtyRect: NSRect) {
        let on = state == .on, track = NSRect(x: bounds.midX - 19, y: bounds.midY - 11, width: 38, height: 22)
        NSGraphicsContext.current?.cgContext.setAlpha(isEnabled ? 1 : 0.5)
        (on ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.2)).setFill()
        NSBezierPath(roundedRect: track, xRadius: 11, yRadius: 11).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: on ? track.maxX - 20 : track.minX + 2, y: track.minY + 2, width: 18, height: 18)).fill()
    }
}

/// The Mac that is used, and its switch.
final class UseItem: NSView {
    let toggle = MenuSwitch()
    private let choose: () -> Void
    private let turn: (Bool) -> Void

    init(name: String, detail: String, on: Bool, enabled: Bool, choose: @escaping () -> Void, turn: @escaping (Bool) -> Void) {
        self.choose = choose
        self.turn = turn
        super.init(frame: .zero)
        let icon = symbol("macmini", .secondaryLabelColor), title = label("Use \(name)", .systemFont(ofSize: 13, weight: .semibold), .labelColor)
        let arrow = symbol("chevron.down", .secondaryLabelColor), text = label(detail, .systemFont(ofSize: 11), .secondaryLabelColor)
        arrow.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
        toggle.state = on ? .on : .off
        toggle.isEnabled = enabled
        toggle.target = self
        toggle.action = #selector(flip)
        toggle.setAccessibilityLabel("Use \(name)")
        sized(self, 46, [icon, title, arrow, text, toggle])
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15), icon.centerYAnchor.constraint(equalTo: centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 20),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9), title.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            arrow.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 4), arrow.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            arrow.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),
            text.leadingAnchor.constraint(equalTo: title.leadingAnchor), text.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14), toggle.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        toolTip = "Choose the Mac, and what runs there"
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func flip() { turn(toggle.state == .on) }
    override func mouseUp(with event: NSEvent) { after(self, choose) }
}

/// What went wrong, under the switch.
final class NoteItem: NSView {
    init(_ text: String) {
        super.init(frame: .zero)
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 11.5)
        label.textColor = .systemRed
        label.isSelectable = false
        label.preferredMaxLayoutWidth = menuWidth - 30
        sized(self, ceil(label.sizeThatFits(NSSize(width: menuWidth - 30, height: 200)).height) + 10, [label])
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -15),
                                     label.topAnchor.constraint(equalTo: topAnchor, constant: 2)])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// A project in the menu: what it is doing, and the one thing to do about it.
final class ProjectRow: NSView {
    private let buttons = NSStackView()
    private let open: () -> Void
    var titles: [String] { buttons.arrangedSubviews.compactMap(\.toolTip) }

    init(name: String, detail: String, symbol image: String, color: NSColor, open: @escaping () -> Void) {
        self.open = open
        super.init(frame: .zero)
        let icon = symbol(image, color), title = label(name, .systemFont(ofSize: 13, weight: .medium), .labelColor), text = label(detail, .systemFont(ofSize: 11), .secondaryLabelColor)
        text.toolTip = detail
        buttons.spacing = 6
        buttons.setHuggingPriority(.required, for: .horizontal)
        sized(self, 44, [icon, title, text, buttons])
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15), icon.centerYAnchor.constraint(equalTo: centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 20),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9), title.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            title.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -10),
            text.leadingAnchor.constraint(equalTo: title.leadingAnchor), text.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            text.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -10),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), buttons.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseUp(with event: NSEvent) { after(self, open) }

    func add(_ symbol: String, _ title: String, _ run: @escaping () -> Void) {
        buttons.addArrangedSubview(RowButton(symbol, title) { [weak self] in after(self, run) })
    }

    func add(_ title: String, prominent: Bool, _ run: @escaping () -> Void) {
        buttons.addArrangedSubview(WordButton(title, prominent) { [weak self] in after(self, run) })
    }
}

private final class WordButton: NSButton {
    private let run: () -> Void
    private let prominent: Bool
    init(_ title: String, _ prominent: Bool, _ run: @escaping () -> Void) {
        self.run = run
        self.prominent = prominent
        super.init(frame: .zero)
        attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: prominent ? NSColor.white : .labelColor])
        isBordered = false
        toolTip = title
        widthAnchor.constraint(equalToConstant: ceil(attributedTitle.size().width) + 20).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        target = self
        action = #selector(press)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func press() { run() }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    // Drawn here for the same reason as the switch.
    override func draw(_ dirtyRect: NSRect) {
        (prominent ? NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.8 : 1) : NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.18 : 0.09)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        super.draw(dirtyRect)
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
        widthAnchor.constraint(equalToConstant: 24).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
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
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 12, y: bounds.midY - 12, width: 24, height: 24), xRadius: 6, yRadius: 6).fill()
        contentTintColor = lit ? .white : isEnabled ? .labelColor : .tertiaryLabelColor
        super.draw(dirtyRect)
    }
}
