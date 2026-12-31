import SwiftUI

/// One place tests run: its switch, what is running there and what ran before.
struct TestRunnerPanel: View {
    let environment: RelayDestination
    @ObservedObject var runner: NetworkRunner
    @ObservedObject var power: HostPower
    @ObservedObject var store: RunStore
    @ObservedObject var installer: Console
    @ObservedObject var library: VMImages
    @ObservedObject var mac: IsolatedMac
    @Binding var destination: RelayDestination
    @Binding var status: TartStatus?
    @Binding var operation: String
    @Binding var copying: Bool
    /// Only the VM shows, in full screen.
    let alone: Bool
    let fullScreen: () -> Void
    let open: (TestRun) -> Void
    @State private var problem = ""
    @State private var locations = false

    private var tart: Bool { environment == .tart }
    private var on: Bool { runner.sharing.contains(environment) }
    private var installing: Bool { installer.running && operation != "status" }
    private var ready: Bool { !tart || (status?.ready == true && !installing) }
    /// The one that is running, else the chosen one.
    private var image: VMImage? {
        if mac.busy { return library.images.first { $0.path == mac.base?.path } }
        return library.images.first { $0.id == library.current } ?? library.images.first(where: \.mac) ?? library.images.first
    }
    private var checking: Bool { tart && status == nil && installer.running && !installing }

    var body: some View {
        VStack(spacing: 0) {
            if alone {
                EmptyView()
            } else {
                PageHeader(title: environment.label, detail: state) { toggle }
            }
            if !alone { Divider() }
            if tart {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        if !mac.busy { notices }
                        VMScreen(mac: mac, library: library, image: image, open: run)
                    }
                    if !alone {
                        Divider()
                        SidePane { options }
                    }
                }
            } else {
                WithOptions { content } options: { options }
            }
        }
        .sheet(isPresented: $locations) {
            VStack(spacing: 14) {
                DisposablePanel(copying: $copying, sharing: runner.active)
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { locations = false }.keyboardShortcut(.cancelAction).disabled(copying)
                }
            }.padding(22).frame(width: 660, height: 560)
        }
    }

    // MARK: Page

    // A run sent to another Mac is in the sidebar only.
    private var running: [TestRun] { store.running.filter { $0.host == nil && $0.environment == environment } }
    private var trouble: String { !problem.isEmpty ? problem : destination == environment ? runner.problem : "" }

    /// Over the VM's screen, and only when there is something to say.
    private var notices: some View {
        VStack(alignment: .leading, spacing: 0) {
            TartSetup(status: $status, installer: installer, operation: $operation, locked: runner.active || copying)
            if !trouble.isEmpty { failure(trouble) }
            if let message = mac.message, message != IsolatedMac.deleted { failure(message) }
            ForEach(running) { run in RunningCard(run: run, runner: runner, expected: store.expected(run)) { open(run) }.padding(.vertical, 12) }
        }.padding(.horizontal, 20).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func failure(_ text: String) -> some View {
        Text(text).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.vertical, 12)
    }

    private var content: some View {
        let running = running
        let finished = store.finished.filter { $0.host == nil && $0.environment == environment }
        return VStack(alignment: .leading, spacing: 24) {
            if on && power.locked == true {
                Label("Unlock this Mac to run native UI tests.", systemImage: "lock.fill").foregroundStyle(.orange)
            }
            if !trouble.isEmpty { Text(trouble).foregroundStyle(.red).textSelection(.enabled) }
            ForEach(running) { run in RunningCard(run: run, runner: runner, expected: store.expected(run)) { open(run) } }
            if running.isEmpty && finished.isEmpty {
                Hero(title: "No tests yet", detail: "Tests that run here appear on this page.", fills: false) { ScreenArt(tart: false) } actions: {}
            } else if !finished.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle("Recent runs")
                    VStack(spacing: 0) { ForEach(finished.prefix(8)) { run in RunRow(run: run) { open(run) } } }
                }
            }
        }
    }

    private var state: String {
        if runner.stopping { return "Turning off…" }
        if on { return runner.address.isEmpty || !runner.confirmed.contains(environment) ? "Turning on…" : "On at \(runner.address)" }
        if checking { return "Checking the VM…" }
        if !ready { return "Set up the VM to test here" }
        return tart ? "Test in a fresh virtual Mac, deleted after every run" : "Test on the signed-in desktop"
    }

    private var toggle: some View {
        HStack(spacing: 10) {
            Text("Tests from other Macs").foregroundStyle(.secondary).accessibilityHidden(true)
            Toggle("Tests from other Macs", isOn: Binding(get: { on }, set: { if $0 { turnOn() } else { runner.turnOff(environment) } }))
                .toggleStyle(.switch).labelsHidden().controlSize(.regular)
                .disabled(runner.stopping || copying || (!on && !ready))
        }.help("Let your other Macs test here. Pair them in Settings.")
    }

    // MARK: Options

    @ViewBuilder private var options: some View {
        if tart {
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
            if let image { VMInfo(image: image, mac: mac, locked: locked) { Task { await library.use(image); check() } } }
        } else {
            title("Temporary test folders", action: "Edit") { locations = true }
            fact("folder", "Test workspace", "Private copy of the project")
            fact("folder", "Temporary home", "Separate from yours")
            fact("folder", "Build and package folders", "Built fresh for every run")
            note("Deleted after the run. Results are kept.")
            Divider().padding(.vertical, 18)
            title("Tests from other Macs", action: nil) {}
            note("They run as you and can reach your files. " + (runner.clients.isEmpty ? "Only pair Macs you trust."
                : "Paired: " + runner.clients.map(\.name).joined(separator: ", ") + "."))
        }
    }

    private func title(_ text: String, action: String?, disabled: Bool = false, run: @escaping () -> Void) -> some View {
        HStack {
            SectionTitle(text)
            Spacer()
            if let action { Button(action, action: run).controlSize(.small).disabled(disabled) }
        }.padding(.bottom, 4)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
    }

    private func fact(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }.lineLimit(1).padding(.vertical, 6).contentShape(Rectangle()).accessibilityElement(children: .combine)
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

    private func turnOn() {
        do {
            try environment.save()
            destination = environment
            problem = ""
            runner.start(environment: environment)
        } catch { problem = error.localizedDescription }
    }
}

private struct RunRow: View {
    let run: TestRun
    let open: () -> Void

    var body: some View {
        let outcome = run.outcome(alive: false)
        Button(action: open) {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: outcome == .passed ? "checkmark" : outcome == .failed ? "xmark" : "stop.fill")
                        .foregroundStyle(outcome == .passed ? Color.ready : outcome == .failed ? .red : .secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(run.scheme).fontWeight(.medium)
                        Text(run.origin).font(.callout).foregroundStyle(.secondary)
                    }.lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                    Text(run.summary(alive: false)).monospacedDigit()
                    Text(run.started, format: .relative(presentation: .named)).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).frame(width: 92, alignment: .trailing)
                }.frame(height: 48).contentShape(Rectangle())
            }
        }.buttonStyle(.plain)
    }
}

private struct RunningCard: View {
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
                Button("Watch", action: open)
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
    let back: () -> Void
    @State private var stopping = false
    @State private var failuresOnly = false

    private var alive: Bool { store.live.contains(run.id) }
    /// Only a VM on this Mac has a screen to show. A test on This Mac uses the desktop itself.
    private var hasScreen: Bool { alive && run.engine == "tart" && run.host == nil }
    private var steps: [String] {
        run.host != nil && ["Copying", "Running"].contains(run.phase) ? ["Copying", "Running"] : run.engine == "tart" ? ["Copying", "Starting VM", "Building", "Testing"]
            : ["Copying", "Building", "Testing"]
    }

    var body: some View {
        let outcome = run.outcome(alive: alive)
        VStack(spacing: 0) {
            PageHeader(title: run.scheme, detail: run.origin + (run.device.map { $0.isEmpty ? "" : ", \($0)" } ?? ""),
                       back: back) {
                if alive {
                    Button(stopping ? "Stopping…" : "Stop") { stopping = true; run.stop(runner) }.disabled(stopping)
                } else if let result = run.result, FileManager.default.fileExists(atPath: result) {
                    Button("Open Results in Xcode") { NSWorkspace.shared.open(URL(fileURLWithPath: result)) }
                }
            }
            Divider()
            HStack(alignment: .top, spacing: 24) {
                if hasScreen {
                    VStack(spacing: 14) { screen; timeline }.frame(maxWidth: .infinity)
                }
                VStack(alignment: .leading, spacing: 14) {
                    summary(outcome)
                    if alive && !hasScreen { timeline }
                    tests
                }.frame(maxWidth: hasScreen ? 280 : .infinity, maxHeight: .infinity, alignment: .topLeading)
            }.padding(.horizontal, 28).padding(.vertical, 22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear { if hasScreen { store.watching = run.id } }
        .onDisappear { store.watching = nil }
    }

    private var screen: some View {
        ZStack {
            Color.black
            if let data = store.frame, let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel("The test Mac’s screen")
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

    @ViewBuilder private func summary(_ outcome: TestRun.Outcome) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if outcome == .running && !run.tests.isEmpty {
                    Text("\(run.passed)").font(.system(size: 40, weight: .bold)).monospacedDigit().contentTransition(.numericText())
                    Text(store.expected(run).map { "passed, \($0) last time" } ?? "tests passed").foregroundStyle(.secondary)
                } else {
                    Text(run.summary(alive: alive)).font(.system(size: 28, weight: .bold))
                }
            }
            if outcome == .running {
                HStack(spacing: 6) {
                    Text(run.started, style: .timer).monospacedDigit().fixedSize()
                    if let now = run.activity { Text(now).lineLimit(1).truncationMode(.middle).help(now) }
                }.foregroundStyle(.secondary)
            }
            if let ended = run.ended {
                let time = Duration.seconds(ended.timeIntervalSince(run.started)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
                Text("\(run.started.formatted(date: .abbreviated, time: .shortened)), \(time)").foregroundStyle(.secondary)
            }
            if let problem = run.problem, !problem.isEmpty { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
        }
    }

    @ViewBuilder private var tests: some View {
        let failed = run.failed
        if failed > 0 && failed < run.tests.count {
            Picker("Show", selection: $failuresOnly) {
                Text("All \(run.tests.count)").tag(false)
                Text("\(failed) failed").tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        // Failures lead a finished run. A running one follows its newest test.
        let list = failuresOnly ? run.tests.filter { $0.state == "failed" }
            : alive ? run.tests.reversed() : run.tests.filter { $0.state == "failed" } + run.tests.filter { $0.state != "failed" }
        if list.isEmpty {
            Text(alive ? run.host == nil || run.phase != "Running" ? "Tests appear here as they run." : "\(run.place) returns the tests when the run ends."
                 : "No individual tests were reported.").foregroundStyle(.secondary)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) { ForEach(list) { test($0) } }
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
            Divider()
            ZStack {
                Color.black
                SessionPreview(job: job, content: monitor.content[job.id], large: true).environment(\.colorScheme, .dark)
            }.clipShape(.rect(cornerRadius: 12)).padding(28)
        }
        .onAppear { monitor.windowIDs.insert(job.id); monitor.refresh() }
        .onDisappear { monitor.windowIDs.remove(job.id); monitor.releaseHidden() }
    }
}
