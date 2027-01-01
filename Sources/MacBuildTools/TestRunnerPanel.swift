import SwiftUI

/// This Mac's own VM: its screen, its images and whether other Macs' tests run in it.
struct TartPanel: View {
    @ObservedObject var runner: NetworkRunner
    @ObservedObject var store: RunStore
    @ObservedObject var installer: Console
    @ObservedObject var library: VMImages
    @ObservedObject var mac: IsolatedMac
    @Binding var status: TartStatus?
    @Binding var operation: String
    @Binding var copying: Bool
    /// Only the VM shows, in full screen.
    let alone: Bool
    let fullScreen: () -> Void
    let open: (TestRun) -> Void

    private var on: Bool { runner.wanted.contains(.tart) || runner.sharing.contains(.tart) }
    private var installing: Bool { installer.running && operation != "status" }
    private var ready: Bool { status?.ready == true && !installing }
    /// The one that is running, else the chosen one.
    private var image: VMImage? {
        if mac.busy { return library.images.first { $0.path == mac.base?.path } }
        return library.images.first { $0.id == library.current } ?? library.images.first(where: \.mac) ?? library.images.first
    }
    private var checking: Bool { status == nil && installer.running && !installing }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                if !mac.busy { notices }
                VMScreen(mac: mac, library: library, image: image, changed: check, open: run)
            }
            if !alone {
                Divider()
                SidePane { options }
            }
        }
    }

    // MARK: Page

    // A run sent to another Mac is on its project's page.
    private var running: [TestRun] { store.running.filter { $0.host == nil && $0.environment == .tart } }

    /// Over the VM's screen, and only when there is something to say.
    private var notices: some View {
        VStack(alignment: .leading, spacing: 0) {
            TartSetup(status: $status, installer: installer, operation: $operation, locked: runner.active || copying)
            if !runner.problem.isEmpty { failure(runner.problem) }
            if let message = mac.message, message != IsolatedMac.deleted { failure(message) }
            ForEach(running) { run in RunningCard(run: run, runner: runner, expected: store.expected(run)) { open(run) }.padding(.vertical, 12) }
        }.padding(.horizontal, 20).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func failure(_ text: String) -> some View {
        Text(text).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.vertical, 12)
    }

    private var state: String {
        if runner.stopping { return "Turning off…" }
        if on { return runner.active && !runner.confirmed.contains(.tart) ? "Turning on…" : "Their Mac app tests run in a new VM each time." }
        if checking { return "Checking the VM…" }
        return ready ? "Run their tests in a new VM, deleted after each." : "Set up the VM first."
    }

    private var toggle: some View {
        OptionToggle(title: "Test in this VM for other Macs", detail: state,
                     value: Binding(get: { on }, set: { runner.testInVM($0) }))
            .disabled(runner.stopping || runner.undecided || copying || (!on && !ready))
    }

    // MARK: Options

    @ViewBuilder private var options: some View {
        let locked = runner.active || !running.isEmpty
        if mac.busy {
            HStack(spacing: 8) {
                Button(action: fullScreen) { Text("Full Screen").frame(maxWidth: .infinity) }
                    .help("Press Control-Command-F to leave").disabled(mac.machine == nil)
                Button { Task { await mac.stop() } } label: { Text("Stop").frame(maxWidth: .infinity) }
                    .help("Stop and delete this copy").disabled(mac.message == IsolatedMac.deleted)
            }.controlSize(.large).padding(.bottom, 20)
        } else {
            VMImageList(library: library, selected: image, changed: check, locked: locked, open: run)
            Divider().padding(.vertical, 18)
        }
        if let image {
            VMInfo(image: image, mac: mac, locked: locked) { Task { await library.use(image); check() } }
            Divider().padding(.top, 18)
        }
        toggle
    }

    /// The chosen image may be ready where the one before was not.
    private func check() {
        guard !installer.running else { return }
        operation = "status"
        installer.start(["vm", "status"], cwd: .temporaryDirectory)
    }

    private func run(_ image: VMImage) {
        library.current = image.id
        mac.start(base: URL(fileURLWithPath: image.path))
    }

}

struct RunningCard: View {
    let run: TestRun
    let runner: NetworkRunner
    let expected: Int?
    let open: () -> Void
    @State private var stopping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button(action: open) {
                    HStack(spacing: 6) {
                        Text(run.scheme).font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Text(run.started, style: .timer).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                    .multilineTextAlignment(.trailing).frame(width: 64, alignment: .trailing)
                Button(run.isApp ? "Show Window" : "Watch", action: open)
                Button(stopping ? "Stopping…" : "Stop") { stopping = true; run.stop(runner) }.disabled(stopping)
            }
            Text(run.origin).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).padding(.top, -8)
            RunProgress(run: run, expected: expected)
            HStack {
                Text(run.summary(alive: true))
                Spacer()
                if let now = run.activity { Text("Now: " + now).lineLimit(1).truncationMode(.middle) }
            }.font(.callout).foregroundStyle(.secondary)
        }
        .padding(18).background(.primary.opacity(0.03), in: .rect(cornerRadius: 12))
    }
}

struct RunProgress: View {
    let run: TestRun
    let expected: Int?
    var body: some View {
        // A guess from the last run never fills the bar before the tests are over.
        if let expected, expected > 0, !run.tests.isEmpty {
            ProgressView(value: min(0.97, Double(run.tests.count - run.count("running")) / Double(expected)))
        } else {
            ProgressView().progressViewStyle(.linear)
        }
    }
}

// MARK: One run

/// A run's tests, beside the VM's screen while it is testing.
struct RunPage: View {
    let run: TestRun
    @ObservedObject var store: RunStore
    let runner: NetworkRunner
    let back: (() -> Void)?
    @State private var stopping = false
    @ObservedObject var focus: AppFocus
    private var showing: Bool { focus.showing == run.id }

    var body: some View {
        VStack(spacing: 0) {
            if focus.alone { AppBar(run: run, focus: focus) { stopping = true; store.stop(run, runner) } } else {
                PageHeader(title: run.scheme, detail: run.origin + (run.device.map { $0.isEmpty ? "" : ", \($0)" } ?? ""), back: back) {
                    if store.live.contains(run.id) {
                        if run.isApp, run.phase == "Open", showing {
                            Button("Hide App") { focus.showing = nil }
                            ToolGroup { FocusButton(focus: focus) }
                        }
                        Button(stopping ? "Stopping…" : "Stop") { stopping = true; store.stop(run, runner) }.disabled(stopping)
                    } else if let result = run.result, FileManager.default.fileExists(atPath: result) {
                        Button("Show Log") { NSWorkspace.shared.open(URL(fileURLWithPath: result)) }.help("Open the full result in Xcode")
                    }
                    if run.isApp { DetailsButton() }
                }
            }
            if run.isApp { AppPage(run: run, store: store, focus: focus) } else { RunBody(run: run, store: store) }
        }
    }
}

/// A test while it runs, and what came of it after.
struct RunBody: View {
    let run: TestRun
    @ObservedObject var store: RunStore
    @State private var passedShown = false

    private var alive: Bool { store.live.contains(run.id) }
    /// A VM here always has a screen to show. Anything else has once its first picture came.
    private var hasScreen: Bool { alive && ((run.engine == "tart" && run.host == nil) || store.frame != nil) }
    private var steps: [String] {
        run.host != nil && ["Copying", "Running"].contains(run.phase) ? ["Copying", "Running"] : run.engine == "tart" ? ["Copying", "Starting VM", "Building", "Testing"]
            : ["Copying", "Building", "Testing"]
    }

    var body: some View {
        Group {
            if alive {
                HStack(alignment: .top, spacing: 24) {
                    if hasScreen {
                        VStack(spacing: 14) { screen; timeline }.frame(maxWidth: .infinity)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        summary
                        if !hasScreen { timeline }
                        tests
                    }.frame(maxWidth: hasScreen ? 280 : .infinity, maxHeight: .infinity, alignment: .topLeading)
                }.padding(.horizontal, 28).padding(.vertical, 22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else { result }
        }
        .onAppear { if alive { store.watching = run.id } }
        // The next page appears before this one goes.
        .onDisappear { if store.watching == run.id { store.watching = nil } }
    }

    private var screen: some View {
        ZStack {
            Color.black
            if let data = store.frame, let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel("The app being tested")
            } else {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Connecting to the VM’s screen…").foregroundStyle(.secondary)
                }.environment(\.colorScheme, .dark)
            }
        }
        .aspectRatio(1440 / 900, contentMode: .fit).clipShape(.rect(cornerRadius: 12))
        .overlay(alignment: .bottomLeading) {
            if let current = run.current {
                Text(current).fontWeight(.medium).lineLimit(1).truncationMode(.middle).foregroundStyle(.white)
                    .padding(.horizontal, 13).padding(.vertical, 7).background(.black.opacity(0.78), in: .capsule).padding(14)
            }
        }
    }

    private var timeline: some View {
        let now = steps.firstIndex(of: run.phase) ?? -1
        return HStack(alignment: .top, spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                VStack(alignment: .leading, spacing: 7) {
                    Capsule().fill(index < now ? Color.ready : index == now ? Color.accentColor : Color(nsColor: .separatorColor)).frame(height: 5)
                    Text(step).fontWeight(index == now ? .semibold : .regular).foregroundStyle(index > now ? .secondary : .primary).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel("Step: " + run.phase)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if !run.tests.isEmpty {
                    Text("\(run.passed)").font(.system(size: 40, weight: .bold)).monospacedDigit().contentTransition(.numericText())
                    Text(store.expected(run).map { "passed, \($0) last time" } ?? "tests passed").foregroundStyle(.secondary)
                } else {
                    Text(run.summary(alive: true)).font(.system(size: 28, weight: .bold))
                }
            }
            HStack(spacing: 6) {
                Text(run.started, style: .timer).monospacedDigit().fixedSize()
                if let now = run.activity { Text(now).lineLimit(1).truncationMode(.middle).help(now) }
            }.foregroundStyle(.secondary)
        }
    }

    /// A running test follows its newest line.
    @ViewBuilder private var tests: some View {
        if run.tests.isEmpty {
            Text(run.host == nil || run.phase != "Running" ? "Tests appear here as they run." : "\(run.place) returns the tests when the run ends.").foregroundStyle(.secondary)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) { ForEach(run.tests.reversed()) { test($0) } }
        }
    }

    // MARK: After it ended

    private var result: some View {
        let failed = run.tests.filter { $0.state == "failed" }, passed = run.tests.filter { $0.state == "passed" }, rest = run.tests.count - failed.count - passed.count
        return PageScroll {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(run.line(alive: false)).font(.system(size: 24, weight: .bold)).padding(.bottom, 14)
                if let problem = run.problem, !problem.isEmpty {
                    Text(problem).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.bottom, 14)
                }
                if run.tests.isEmpty { Text("No single tests were reported. The log says more.").foregroundStyle(.secondary) }
                ForEach(failed) { failure($0) }
                if !passed.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle").foregroundStyle(Color.ready).frame(width: 18)
                        Text((failed.isEmpty && run.outcome(alive: false) == .passed ? "Each test" : "\(passed.count) test\(passed.count == 1 ? "" : "s") passed") + (rest > 0 ? ", \(rest) skipped" : ""))
                        Spacer()
                        Button(passedShown ? "Hide" : "Show") { passedShown.toggle() }.buttonStyle(.link)
                    }.frame(height: 44)
                    if passedShown { ForEach(passed) { test($0) } }
                }
            }
        }
    }

    private func failure(_ item: TestRun.Test) -> some View {
        let (message, place) = item.told
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.red).frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).fontWeight(.semibold).lineLimit(2).truncationMode(.middle)
                    if !message.isEmpty { Text(message).fixedSize(horizontal: false, vertical: true) }
                    if !place.isEmpty { Text(place).font(.callout).foregroundStyle(.secondary) }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.vertical, 13)
            Divider()
        }
    }

    private func test(_ item: TestRun.Test) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Group {
                    switch item.state {
                    case "passed": Image(systemName: "checkmark").foregroundStyle(Color.ready)
                    case "failed": Image(systemName: "xmark").foregroundStyle(.red)
                    case "running": ProgressView().controlSize(.mini)
                    default: Image(systemName: "minus").foregroundStyle(.secondary)
                    }
                }.fontWeight(.semibold).frame(width: 16)
                Text(item.name).font(.system(size: 12, weight: item.state == "failed" ? .semibold : .regular, design: .monospaced))
                    .lineLimit(1).truncationMode(.head).help(item.name).frame(maxWidth: .infinity, alignment: .leading)
                if let seconds = item.seconds {
                    Text(seconds.formatted(.number.precision(.fractionLength(1))) + " s").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            }.frame(height: 30)
            if let message = item.message {
                Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(.leading, 26).padding(.bottom, 8)
            }
        }.accessibilityElement(children: .combine).accessibilityValue(item.state)
    }
}

extension TestRun.Test {
    /// What went wrong, and the file and line that Xcode put after it.
    var told: (message: String, place: String) {
        guard let message else { return ("", "") }
        guard let match = message.firstMatch(of: /\s*\(([^()\/]+\.\w+):(\d+)(?::\d+)?\)$/) else { return (message, "") }
        return (String(message[..<match.range.lowerBound]), "\(match.1), line \(match.2)")
    }
}

// MARK: Other sessions

/// A command or a test on a virtual display, with its live picture.
struct SessionPage: View {
    let job: Activity
    @ObservedObject var monitor: ActivityMonitor
    let openWindow: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: job.project, detail: job.kind.rawValue) {
                if job.childPID != nil { UsageLabels(job: job) }
                Button("Open in Window", action: openWindow)
            }
            ZStack {
                Color.black
                SessionPreview(job: job, content: monitor.content[job.id], large: true).environment(\.colorScheme, .dark)
            }.clipShape(.rect(cornerRadius: 12)).padding(28)
        }
        .onAppear { monitor.windowIDs.insert(job.id); monitor.refresh() }
        .onDisappear { monitor.windowIDs.remove(job.id); monitor.releaseHidden() }
    }
}
