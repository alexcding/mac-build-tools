import SwiftUI

/// Which app is shown live in the window, and whether it has the window to itself.
@MainActor final class AppFocus: ObservableObject {
    /// The run's ID.
    @Published var showing: String? { didSet { if showing == nil { alone = false }; if showing != oldValue { size = nil; app = nil; phone = nil; device = nil } } }
    @Published var alone = false
    @Published var size: CGSize?
    /// A Mac app's windows together. The window around them is as large, and each follows the other.
    @Published var app: AppWindowSize?
    /// Nil for a Mac's app, which has no device around it.
    weak var phone: AppViewer?
    weak var viewer: AppViewer?
    var device: String?

    weak var window: NSWindow?
    /// The window as it was before an app had it to itself.
    private var wide: CGRect?
    private var placing = false
    private var sent = Date.distantPast

    private var isPhone: Bool { device?.isEmpty == false }

    /// An app by itself, without the rest of the window.
    func open(_ run: TestRun) {
        showing = run.id
        device = run.device
        alone = true
    }

    /// The window's content around an app this size, no larger than the screen has room for.
    /// natural: in points, and never larger than it is.
    static func fit(_ app: CGSize, phone: Bool, height: CGFloat, within most: CGSize, natural: Bool = false) -> CGSize {
        let around = around(phone), whole = phone ? AppFrame.around(app) : app
        // On its side a phone is as long as it was high.
        let long = phone ? max(whole.width, whole.height) : whole.height
        let scale = min((min(natural ? most.height : height, most.height) - around.height) / long, (most.width - around.width) / whole.width, natural ? 1 : .infinity)
        return CGSize(width: max(AppBar.least.width, whole.width * scale + around.width), height: max(AppBar.least.height, whole.height * scale + around.height))
    }

    static func around(_ phone: Bool) -> CGSize { CGSize(width: 2 * AppBar.margin, height: AppBar.height + AppBar.margin + (phone ? AppBar.margin + AppBar.controls : 0)) }

    /// Before its first picture.
    private var guess: CGSize { !isPhone ? CGSize(width: 900, height: 600) : device?.hasPrefix("iPad") == true ? CGSize(width: 1640, height: 2360) : CGSize(width: 736, height: 1600) }

    /// Around the app alone, and back to what it was.
    func place(animate: Bool = true) {
        guard let window, !window.styleMask.contains(.fullScreen), let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var frame = window.frame
        if alone {
            if wide == nil { wide = frame }
            let size = Self.fit(app?.size ?? size ?? guess, phone: isPhone, height: wide?.height ?? frame.height, within: screen.size, natural: app != nil || (size == nil && !isPhone))
            frame = CGRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height, width: size.width, height: size.height)
        } else if let wide {
            frame = CGRect(x: frame.midX - wide.width / 2, y: frame.maxY - wide.height, width: wide.width, height: wide.height)
            self.wide = nil
        }
        // A window that can't change its size there can't here.
        let fixed = alone && app?.resizable == false
        if window.styleMask.contains(.resizable) == fixed { if fixed { window.styleMask.remove(.resizable) } else { window.styleMask.insert(.resizable) } }
        frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
        frame.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
        guard abs(frame.width - window.frame.width) > 1 || abs(frame.height - window.frame.height) > 1 else { return }
        placing = true
        window.setFrame(frame, display: true, animate: animate && window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        placing = false
    }

    /// The person gave the window another size, so the app gets it too. ended: the last of a drag.
    func resized(ended: Bool) {
        guard alone, !placing, let window, app?.resizable == true, window.inLiveResize || ended else { return }
        // Each takes the app a moment.
        guard ended || Date().timeIntervalSince(sent) > 0.08 else { return }
        sent = Date()
        let around = Self.around(false)
        viewer?.resize(CGSize(width: window.frame.width - around.width, height: window.frame.height - around.height))
    }

    /// Its windows changed by themselves, or did what they could with the size they were given.
    func follow() { if alone, app != nil, window?.inLiveResize != true { place(animate: false) } }

    /// The window was closed. Nothing is sent for no one.
    func close() { showing = nil }
}

/// Leaves only the app in the window, or brings the rest back.
struct FocusButton: View {
    @ObservedObject var focus: AppFocus
    var body: some View {
        Button { focus.alone.toggle() } label: { ToolSymbol(name: focus.alone ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left") }
            .help(focus.alone ? "Expand to view all controls" : "Show only the app").accessibilityLabel(focus.alone ? "Expand" : "Show Only the App")
            .keyboardShortcut("s", modifiers: [.command, .control]).disabled(focus.size == nil)
    }
}

/// Shows or hides what is told beside an app.
struct DetailsButton: View {
    @AppStorage("appDetails") private var shown = true
    var body: some View {
        ToolGroup { Button { shown.toggle() } label: { ToolSymbol(name: "info").foregroundStyle(shown ? Color.accentColor : .primary) } }
            .help(shown ? "Hide Details" : "Show Details").accessibilityLabel(shown ? "Hide Details" : "Show Details")
    }
}

/// Under the device, as in Xcode's Device Hub: Home, a picture of the screen, and turning it.
private struct DeviceBar: View {
    @ObservedObject var viewer: AppViewer
    let name: String
    @State private var shot: (image: NSImage, file: URL)?
    @State private var round = 0

    var body: some View {
        HStack(spacing: 8) {
            ToolGroup {
                button("square.grid.3x3.fill", "Home") { viewer.send(AppInput(kind: .keyDown, key: 4, flags: NSEvent.ModifierFlags([.command, .shift]).rawValue)) }
                button("camera.viewfinder", "Screenshot") {
                    viewer.took = { save($0) }
                    viewer.send(AppInput(kind: .screenshot))
                }
            }
            ToolGroup { button("rectangle.portrait.rotate", "Rotate") { viewer.send(AppInput(kind: .turn)) } }
        }
        .overlay(alignment: .bottom) { if let shot { preview(shot.image, shot.file).offset(y: -44).transition(.opacity) } }
        .animation(.easeOut(duration: 0.15), value: shot?.file)
    }

    private func button(_ symbol: String, _ title: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { ToolSymbol(name: symbol) }.help(title).accessibilityLabel(title)
    }

    /// For a moment. It can be dragged to another app.
    private func preview(_ image: NSImage, _ file: URL) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 64, maxHeight: 64).clipShape(.rect(cornerRadius: 5)).onDrag { NSItemProvider(object: file as NSURL) }
            Text("Saved to Desktop").font(.callout)
            Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: { Image(systemName: "arrow.right.circle.fill").font(.system(size: 16)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Show in Finder").accessibilityLabel("Show in Finder")
        }.fixedSize().padding(8).background(.regularMaterial, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1))).shadow(color: .black.opacity(0.15), radius: 8, y: 3)
    }

    private func save(_ image: NSImage) {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let file = URL.desktopDirectory.appending(path: "\(name.replacingOccurrences(of: "/", with: "-")) \(day.string(from: Date())).png")
        guard let data = image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]), (try? data.write(to: file)) != nil else { return NSSound.beep() }
        shot = (image, file)
        round += 1
        let now = round
        Task {
            try? await Task.sleep(for: .seconds(5))
            if round == now { shot = nil }
        }
    }
}

/// An iPhone's own buttons on its edge. The Action button is only there to be seen.
private struct SideButtons: View {
    let turned: Bool
    let press: (String) -> Void
    /// Where each is on an upright phone: its side, and how far down it begins and how long it is, of the whole height.
    private static let all: [(name: String, title: String, left: Bool, from: CGFloat, long: CGFloat)] = [
        ("", "Action", true, 0.165, 0.036), ("volume-up", "Volume Up", true, 0.228, 0.066), ("volume-down", "Volume Down", true, 0.312, 0.066), ("lock", "Sleep/Wake", false, 0.262, 0.105)
    ]

    var body: some View {
        GeometryReader { space in
            let long = max(space.size.width, space.size.height), thick = max(2.5, long * 0.0045)
            ForEach(Self.all, id: \.title) { item in
                let length = item.long * long, along = (item.from + item.long / 2) * long
                // On its left side, what was left is at the bottom.
                let outside = turned ? (item.left ? space.size.height + thick / 2 : -thick / 2) : (item.left ? -thick / 2 : space.size.width + thick / 2)
                RoundedRectangle(cornerRadius: thick / 2).fill(Color(white: 0.28)).overlay(RoundedRectangle(cornerRadius: thick / 2).strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
                    .frame(width: turned ? length : thick, height: turned ? thick : length)
                    // Wider to hit than to see.
                    .padding(turned ? .vertical : .horizontal, 4).contentShape(Rectangle())
                    .onTapGesture { if !item.name.isEmpty { press(item.name) } }
                    .help(item.title).accessibilityLabel(item.title).accessibilityAddTraits(.isButton)
                    .position(x: turned ? along : outside, y: turned ? outside : along)
            }
        }
    }
}

/// Takes the window along, as a title bar does.
struct WindowHandle: NSViewRepresentable {
    final class Handle: NSView { override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) } }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {}
}

/// The bar over an app that has the window to itself, beside the window's own buttons.
struct AppBar: View {
    static let height: CGFloat = 54, margin: CGFloat = 14, controls: CGFloat = 50, least = CGSize(width: 300, height: 220)
    let run: TestRun
    @ObservedObject var focus: AppFocus
    let stop: () -> Void
    private var device: String? { run.device?.isEmpty == false ? run.device : nil }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                Text(device ?? run.scheme).font(.system(size: 14, weight: .bold))
                Text(device == nil ? "On \(run.place)" : "\(run.scheme) on \(run.place)").font(.system(size: 12)).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.tail).allowsHitTesting(false).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            ToolGroup {
                FocusButton(focus: focus)
                Menu {
                    Button("Hide App") { focus.showing = nil }
                    Button("Stop App", action: stop)
                } label: { ToolSymbol(name: "ellipsis") }.menuStyle(.button).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
            }
        }.padding(.leading, 92).padding(.trailing, 10).frame(height: Self.height).background { WindowHandle() }
    }
}

/// A phone's or an iPad's edge and round corners, which the pictures of its screen have not.
struct AppFrame: ViewModifier {
    static let bezel: CGFloat = 0.04
    /// A screen with the edge around it, as wide on each side.
    static func around(_ screen: CGSize) -> CGSize {
        let edge = 2 * bezel * min(screen.width, screen.height)
        return CGSize(width: screen.width + edge, height: screen.height + edge)
    }

    let device: String?

    private var corner: CGFloat { device?.hasPrefix("iPad") == true ? 0.03 : device?.contains(" SE") == true ? 0.01 : 0.13 }

    func body(content: Content) -> some View {
        if device?.isEmpty == false {
            GeometryReader { space in
                let short = min(space.size.width, space.size.height), edge = short * Self.bezel / (1 + 2 * Self.bezel)
                content.clipShape(.rect(cornerRadius: short * corner, style: .continuous)).padding(edge)
                    .background(.black, in: .rect(cornerRadius: short * corner + edge, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: short * corner + edge, style: .continuous).strokeBorder(Color(white: 0.24), lineWidth: max(1.5, edge * 0.32)))
            }
        } else { content.clipShape(.rect(cornerRadius: 8)) }
    }
}

/// An app on another Mac: how it got there first, and the app itself once it is asked for. Nothing is sent here until then.
struct AppPage: View {
    let run: TestRun
    @ObservedObject var store: RunStore
    @ObservedObject var focus: AppFocus
    var report: HostReport?
    @StateObject private var viewer = AppViewer()
    @AppStorage("appDetails") private var details = true

    private var alive: Bool { store.live.contains(run.id) }
    /// Only the Mac that sent it has a way in.
    private var open: Bool { alive && run.phase == "Open" && run.sender == nil && run.host != nil }
    private var live: Bool { open && focus.showing == run.id }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Group {
                if live { AppScreen(run: run, viewer: viewer, alone: focus.alone) } else { AppSummary(run: run, alive: alive, show: open ? { focus.showing = run.id } : nil) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if details, !(live && focus.alone) {
                Divider()
                AppDetails(run: run, stats: live ? viewer.stats : nil, size: viewer.size, report: report)
            }
        }
        .onChange(of: live, initial: true) { if live, let host = run.host { viewer.start(host: host, run: run.id) } else { viewer.stop(); leave() } }
        .onChange(of: viewer.size) {
            guard live, let size = viewer.size else { return }
            focus.device = run.device
            focus.viewer = viewer
            focus.phone = run.device?.isEmpty == false ? viewer : nil
            focus.size = size
        }
        .onChange(of: viewer.window) {
            guard live else { return }
            focus.viewer = viewer
            focus.app = viewer.window
        }
        .onDisappear { viewer.stop(); leave() }
    }

    private func leave() { if focus.showing == run.id { focus.showing = nil } }
}

/// The app, as large as the page allows. Only its own windows or its simulator are in the picture.
private struct AppScreen: View {
    let run: TestRun
    @ObservedObject var viewer: AppViewer
    let alone: Bool
    private var phone: Bool { run.device?.isEmpty == false }

    var body: some View {
        if let size = viewer.size {
            VStack(spacing: 0) {
                AppVideoView(layer: viewer.layer, turned: viewer.turned).accessibilityLabel("\(run.scheme), open on \(run.place)")
                    .overlay { if viewer.takesInput { AppInputView { viewer.send($0) } } }
                    .modifier(AppFrame(device: run.device))
                    // The frame's edge goes around it.
                    .aspectRatio(phone ? AppFrame.around(size) : size, contentMode: .fit)
                    .background { if run.device?.hasPrefix("iPhone") == true, run.device?.contains(" SE") != true { SideButtons(turned: viewer.turned) { viewer.send(AppInput(kind: .press, text: $0)) } } }
                    .shadow(color: .black.opacity(0.18), radius: alone ? 5 : 10, y: alone ? 2 : 4)
                    // A Mac app is never shown larger than it is.
                    .frame(maxWidth: viewer.window?.size.width, maxHeight: viewer.window?.size.height)
                    .padding(alone ? AppBar.margin : 22).padding(.top, alone && !phone ? -AppBar.margin : 0).frame(maxWidth: .infinity, maxHeight: .infinity)
                if phone, viewer.takesInput { DeviceBar(viewer: viewer, name: run.scheme).frame(height: AppBar.controls, alignment: .top).padding(.bottom, alone ? 0 : 6) }
                // Where it is as on any Mac or phone, it says only what is wrong.
                if !(alone || phone) || !viewer.problem.isEmpty || !viewer.takesInput { Text(!viewer.problem.isEmpty ? viewer.problem : viewer.takesInput ? "Click and type in the app as usual."
                     : "You can only watch. To click and type here, choose Allow Accessibility in Mac Build Tools’ Settings on \(run.place), then run it again.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 20).padding(.bottom, 16) }
            }
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text(phone ? "Waiting for the simulator…" : "Waiting for the app’s window…").font(.title3.weight(.semibold))
                if !viewer.problem.isEmpty { Text(viewer.problem).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// What an app's run went through, as its page tells it.
struct AppStage: Equatable, Identifiable {
    enum State { case done, going, failed }
    let id: String
    let text: String
    let state: State
    /// Nil while it goes on.
    let seconds: Double?
    let since: Date

    static func list(_ run: TestRun, alive: Bool) -> [Self] {
        let steps = run.steps ?? []
        // The other Mac unpacks what this one sent, which is one thing to whoever waits.
        func kind(_ name: String) -> String? {
            switch name {
            case "Copying", "Running": "send"
            case "Queued", "Waiting", "Waiting for another build": "wait"
            case "Starting VM", "Building": "build"
            default: nil
            }
        }
        var found: [(kind: String, seconds: Double, since: Date, going: Bool, last: Bool)] = []
        for (index, step) in steps.enumerated() {
            guard let kind = kind(step.name) else { continue }
            let next = index + 1 < steps.count ? steps[index + 1].at : nil
            let seconds = (next ?? run.ended ?? step.at).timeIntervalSince(step.at), going = next == nil && alive
            let last = next == nil || steps[(index + 1)...].allSatisfy { $0.name == "Finished" }
            if let at = found.firstIndex(where: { $0.kind == kind }) {
                found[at] = (kind, found[at].seconds + seconds, going ? step.at : found[at].since, going, last)
            } else { found.append((kind, seconds, step.at, going, last)) }
        }
        return found.compactMap { item in
            // A turn that came at once is not worth a line.
            if item.kind == "wait", !item.going, item.seconds < 2 { return nil }
            let failed = !item.going && item.last && !alive && run.ended != nil && run.opened != true && run.stopped != true && run.code != 0
            let size = run.sent.map { $0.formatted(.byteCount(style: .file)) }
            let text: String = switch item.kind {
            case "send": item.going || failed ? "Sending the project" : "Sent " + (size.map { "\($0) of changes" } ?? "the project")
            case "wait": item.going ? "Waiting for its turn" : "Waited for its turn"
            default: item.going || failed ? "Building \(run.scheme)" : run.opened == true ? "Built \(run.scheme)" : "Building \(run.scheme)"
            }
            return Self(id: item.kind, text: text, state: item.going ? .going : failed ? .failed : .done, seconds: item.going ? nil : item.seconds, since: item.since)
        }
    }

    static func time(_ seconds: Double) -> String {
        Duration.seconds(max(1, seconds.rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }
}

private struct AppSummary: View {
    let run: TestRun
    let alive: Bool
    let show: (() -> Void)?

    private var title: String {
        if alive { return run.phase == "Open" ? "\(run.scheme) is open on \(run.place)" : "Opening \(run.scheme) on \(run.place)" }
        if run.outcome(alive: false) == .failed { return run.opened == true ? "\(run.scheme) quit with an error" : "\(run.scheme) couldn’t open" }
        return "\(run.scheme) is closed"
    }
    private var detail: String? {
        guard alive else { return nil }
        if run.phase == "Open" { return "It stays open until you stop it." }
        return run.activity
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 24, weight: .bold)).fixedSize(horizontal: false, vertical: true)
            if let detail { Text(detail).font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).padding(.top, 6) }
            if let problem = run.problem, !problem.isEmpty {
                Text(problem).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }
            if let show {
                Button(action: show) { Label("Show App", systemImage: run.device?.isEmpty == false ? "iphone" : "macwindow") }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction).padding(.top, 18)
            }
            VStack(spacing: 0) {
                let stages = AppStage.list(run, alive: alive)
                ForEach(stages) { stage in
                    HStack(spacing: 11) {
                        Group {
                            switch stage.state {
                            case .done: Image(systemName: "checkmark.circle").foregroundStyle(Color.ready)
                            case .failed: Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                            case .going: ProgressView().controlSize(.small)
                            }
                        }.font(.system(size: 15)).frame(width: 18)
                        Text(stage.text).font(.system(size: 14, weight: .medium))
                        Spacer(minLength: 12)
                        Group {
                            if let seconds = stage.seconds { Text(AppStage.time(seconds)) } else { Text(stage.since, style: .timer) }
                        }.monospacedDigit().foregroundStyle(.secondary)
                    }.padding(.vertical, 12).accessibilityElement(children: .combine)
                    if stage != stages.last { Divider() }
                }
            }.padding(.top, 22)
        }.frame(maxWidth: 460, alignment: .leading).padding(.horizontal, 32).padding(.vertical, 28).frame(maxWidth: .infinity)
    }
}

/// The column beside it: the video while there is one, the build, and the Mac it is on.
private struct AppDetails: View {
    let run: TestRun
    let stats: AppVideoStats?
    let size: CGSize?
    @StateObject private var mac: RemoteMac

    init(run: TestRun, stats: AppVideoStats?, size: CGSize?, report: HostReport?) {
        self.run = run
        self.stats = stats
        self.size = size
        _mac = StateObject(wrappedValue: RemoteMac(name: run.host, report: report))
    }

    private var took: Double? {
        guard let first = run.steps?.first, let open = run.steps?.first(where: { $0.name == "Open" }) else { return nil }
        return open.at.timeIntervalSince(first.at)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let stats { VideoFacts(stats: stats, size: size) }
                Facts("Build") {
                    DetailRow("Scheme", run.scheme)
                    if !run.branch.isEmpty { DetailRow("Branch", run.branch) }
                    if let device = run.device, !device.isEmpty { DetailRow("Runs on", device) }
                    if let took { DetailRow("Took", AppStage.time(took)) }
                    if let open = run.steps?.first(where: { $0.name == "Open" }) { DetailRow("Opened", open.at.formatted(date: Calendar.current.isDateInToday(open.at) ? .omitted : .abbreviated, time: .shortened)) }
                }
                if let host = run.host {
                    Facts(host) {
                        if let machine = mac.report?.machine {
                            if let chip = machine.chip { DetailRow("Chip", chip) }
                            if let xcode = machine.xcode { DetailRow("Xcode", xcode) }
                            if let free = machine.memoryFree, let all = machine.memory { DetailRow("Memory free", "\(Self.gigabytes(free)) of \(all >> 30) GB") }
                        } else { DetailRow(mac.asked ? "Can’t be reached now" : "Connecting…", "") }
                    }
                }
            }.padding(14)
        }.frame(width: 264)
        .frame(maxHeight: .infinity)
        .task {
            guard run.host != nil else { return }
            while !Task.isCancelled {
                // Nobody is asked for a page no one sees.
                if NSApp?.occlusionState.contains(.visible) == true { await mac.refresh() }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private static func gigabytes(_ bytes: Int64) -> String { (Double(bytes) / 1_073_741_824).formatted(.number.precision(.fractionLength(1))) }
}

private struct VideoFacts: View {
    @ObservedObject var stats: AppVideoStats
    let size: CGSize?

    var body: some View {
        Facts("Live Video") {
            DetailRow("Picture", size.map { "\(Int($0.width)) × \(Int($0.height))" } ?? "Waiting")
            // A screen on which nothing moves sends nothing.
            DetailRow("Rate", stats.pictures == 0 ? "Still" : "\(stats.pictures) a second")
            DetailRow("Data", "\(Int64(stats.bytes).formatted(.byteCount(style: .file, allowedUnits: [.kb, .mb], spellsOutZero: false))) a second")
            DetailRow("Response", stats.delay.map { "\(Int(($0 * 1000).rounded())) ms" } ?? "Click to measure")
        }
    }
}

/// An inspector's group: its name, and its rows on a plate.
private struct Facts<Rows: View>: View {
    let title: String
    let rows: Rows
    init(_ title: String, @ViewBuilder rows: () -> Rows) { self.title = title; self.rows = rows() }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).fontWeight(.semibold).padding(.leading, 10).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { rows }.padding(.vertical, 3).background(.primary.opacity(0.045), in: .rect(cornerRadius: 10))
        }
    }
}

private struct DetailRow: View {
    let title: String, value: String
    init(_ title: String, _ value: String) { self.title = title; self.value = value }
    var body: some View {
        HStack(spacing: 12) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().lineLimit(1).truncationMode(.middle).help(value)
        }.padding(.horizontal, 10).padding(.vertical, 5).accessibilityElement(children: .combine)
    }
}
