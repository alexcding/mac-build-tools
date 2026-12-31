import AppKit
import dnssd
import SwiftUI
import SystemConfiguration

enum RunnerDiscovery {
    static let type = "_macbuildtools._tcp"

    static var hostname: String? {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else { return nil }
        return name + ".local"
    }

    struct Address: Codable, Equatable, Sendable {
        let pin: String
        let host: String
        let port: Int

        init?(_ txt: [String: String]) {
            guard let pin = txt["pin"], pin.utf8.count == 64, pin.allSatisfy(\.isHexDigit),
                  let host = txt["host"], host.hasSuffix(".local"), host.utf8.count <= 70,
                  host.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || $0 == 45 || $0 == 46 }),
                  let port = txt["port"].flatMap(Int.init), (1...65535).contains(port) else { return nil }
            self.pin = pin
            self.host = host
            self.port = port
        }
    }

    // The CLI owns and drains these DNS-SD references synchronously.
    // Resolve on the same interface we saw, including local-only test services.
    private final class Search {
        var references: [DNSServiceRef] = []
        var addresses: [String: Address] = [:]
        var error: Int32 = 0
        func stop() { references.forEach { DNSServiceRefDeallocate($0) }; references.removeAll() }
    }

    private static let found: DNSServiceBrowseReply = { _, flags, interface, code, name, type, domain, context in
        guard let context else { return }
        let search = Unmanaged<Search>.fromOpaque(context).takeUnretainedValue()
        guard code == 0 else { search.error = code; return }
        guard flags & UInt32(kDNSServiceFlagsAdd) != 0, search.references.count < 64 else { return }
        var ref: DNSServiceRef?
        let status = DNSServiceResolve(&ref, 0, interface, name, type, domain, resolved, context)
        if status == 0, let ref { search.references.append(ref) }
    }

    private static let resolved: DNSServiceResolveReply = { _, _, _, code, _, _, port, length, raw, context in
        guard code == 0, let context, let raw else { return }
        let txt = NetService.dictionary(fromTXTRecord: Data(bytes: raw, count: Int(length)))
            .compactMapValues { String(data: $0, encoding: .utf8) }
        guard let addr = Address(txt), addr.port == Int(UInt16(bigEndian: port)) else { return }
        let search = Unmanaged<Search>.fromOpaque(context).takeUnretainedValue()
        search.addresses[addr.pin] = addr
    }

    static func browse(seconds: Double = 2.5, interface: UInt32 = 0) throws -> String {
        let search = Search()
        defer { search.stop() }
        var main: DNSServiceRef?
        let code = DNSServiceBrowse(&main, 0, interface, type, "local.", found, Unmanaged.passUnretained(search).toOpaque())
        guard code == 0, let main else { throw Failure("Bonjour unavailable (\(code)).") }
        search.references.append(main)
        let until = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < until {
            var fds = search.references.map { pollfd(fd: DNSServiceRefSockFD($0), events: Int16(POLLIN), revents: 0) }
            let count = nfds_t(fds.count)
            let ready = poll(&fds, count, 100)
            if ready < 0 && errno != EINTR { throw systemFailure("Bonjour") }
            for i in fds.indices where fds[i].revents != 0 {
                if DNSServiceProcessResult(search.references[i]) != 0 || search.error != 0 {
                    throw Failure("Bonjour failed. Check Local Network permission.")
                }
            }
        }
        let records = search.addresses.values.sorted { $0.host < $1.host }
        return try String(decoding: JSONEncoder().encode(records), as: UTF8.self)
    }

    static func script() throws -> URL {
        let base = toolURL.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        let bundled = base.appendingPathComponent("Resources/Scripts/network.py")
        if FileManager.default.isReadableFile(atPath: bundled.path) { return bundled }
        #if DEBUG
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Scripts/network.py")
        if FileManager.default.isReadableFile(atPath: source.path) { return source }
        #endif
        throw Failure("Use the packaged Mac Build Tools.app to run network tests.")
    }

    static func cli(_ arguments: [String]) throws -> Never {
        let python = "/usr/bin/python3"
        let argv = ([python, "-IB", try script().path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        guard argv.dropLast().allSatisfy({ $0 != nil }) else { throw Failure("Couldn’t prepare arguments.") }
        _ = argv.withUnsafeBufferPointer { execv(python, $0.baseAddress!) }
        throw Failure("Install Xcode or its command line tools.")
    }
}

@MainActor
final class RunnerAdvertisement {
    private var reference: DNSServiceRef?
    var error: (Int32) -> Void = { _ in }

    func start(host: String, port: Int, pin: String, interface: UInt32 = 0) throws {
        guard reference == nil, let value = UInt16(exactly: port), value > 0 else {
            throw Failure("Invalid runner port.")
        }
        let txt = NetService.data(fromTXTRecord: ["host": Data(host.utf8), "pin": Data(pin.utf8),
                                                 "port": Data(String(port).utf8)])
        let context = Unmanaged.passUnretained(self).toOpaque()
        let code = txt.withUnsafeBytes { bytes in
            DNSServiceRegister(&reference, 0, interface, "MacBuildTools-\(pin.prefix(12))", RunnerDiscovery.type, nil, nil, value.bigEndian,
                               UInt16(bytes.count), bytes.baseAddress, Self.registered, context)
        }
        guard code == 0, let reference else { throw Failure("Bonjour could not start (\(code)).") }
        guard DNSServiceSetDispatchQueue(reference, .main) == 0 else {
            stop()
            throw Failure("Bonjour could not register this Mac.")
        }
    }

    private static let registered: DNSServiceRegisterReply = { _, _, result, _, _, _, context in
        guard result != 0, let context else { return }
        let owner = Unmanaged<RunnerAdvertisement>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated { owner.error(result) }
    }

    func stop() {
        if let reference { DNSServiceRefDeallocate(reference) }
        reference = nil
    }

    isolated deinit { stop() }
}

@MainActor final class NetworkRunner: ObservableObject {
    struct Client: Identifiable, Decodable, Sendable {
        let id: String
        let name: String
        let state: String
        var role: String?
    }
    struct Update: Decodable, Sendable {
        let pin: String
        let port: Int
        let clients: [Client]
        let invitation: String?
        let expired: Bool?
        let engines: [String]?
        let problem: String?
        /// An admin on another Mac changed what is on, or how this Mac sleeps.
        var applied: Bool?
        var display: String?
        /// An admin on another Mac asked for the newest version.
        var update: Bool?
    }
    @Published var clients: [Client] = []
    @Published var address = ""
    @Published var problem = ""
    @Published var active = false
    @Published var stopping = false
    /// What the person turned on, and what the service says is on.
    @Published private(set) var sharing: Set<RelayDestination> = []
    @Published private(set) var confirmed: Set<RelayDestination> = []
    /// Where paired Macs' work runs, kept across restarts. Empty until this Mac first paired with one.
    @Published private(set) var wanted: Set<RelayDestination> = []
    /// Macs are paired, and the switch an earlier version had was off. Nothing listens until the person says which.
    @Published private(set) var undecided = false
    /// Whether any Mac may use this one, which is all that turns listening on.
    private let paired: @MainActor () -> Bool
    /// An invitation was asked for and has not come yet.
    @Published private(set) var inviting = false
    /// The service was started here for paired Macs, so it ends with the last of them.
    private var rests = false
    private let defaults: UserDefaults?
    /// Tests put their own service here.
    var begin: ((RelayDestination) -> Void)?
    private var retry: Task<Void, Never>?
    private var failures = 0
    @Published var invitation = ""
    @Published var copied = false
    /// What paired Macs are told about this app, and what an admin there may set.
    var about: () -> [String: String] = { [:] }
    var setDisplay: (DisplayPolicy) -> Void = { _ in }
    var update: () -> Void = {}
    private let service = RunnerAdvertisement()
    private var input: FileHandle?
    private var helper: Process?
    private var clipboard: Int?
    private var expiry: Task<Void, Never>?
    private var assertion: NSObjectProtocol?

    /// Without defaults nothing is remembered, and no Mac is paired.
    init(defaults: UserDefaults? = nil, paired: (@MainActor () -> Bool)? = nil) {
        self.defaults = defaults
        self.paired = paired ?? { defaults != nil && Self.hasClients() }
        wanted = Set((defaults?.stringArray(forKey: "acceptsWork") ?? []).compactMap(RelayDestination.init))
    }

    private static var clientsFile: URL { RunnerLocations.file.deletingLastPathComponent().appendingPathComponent("Host/clients.json") }

    private static func hasClients() -> Bool {
        guard let data = try? Data(contentsOf: clientsFile), let list = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return !list.isEmpty
    }

    private func remember(_ next: Set<RelayDestination>) {
        wanted = next
        defaults?.set(next.map(\.rawValue).sorted(), forKey: "acceptsWork")
    }

    /// Listens while a paired Mac may use this one. Without any, nothing is on the network.
    func resume() {
        guard paired() else { return }
        guard !wanted.isEmpty else { undecided = true; return }
        open()
    }

    private func open() {
        rests = true
        for environment in RelayDestination.allCases where wanted.contains(environment) && !sharing.contains(environment) {
            if let begin { begin(environment) } else { start(environment: environment) }
        }
        if !active { again() }
    }

    /// The person's answer for Macs that paired before, while the switch was off.
    func decide(keep: Bool) {
        undecided = false
        if keep { remember([.mac]); resume() } else { try? FileManager.default.removeItem(at: Self.clientsFile) }
    }

    /// One Mac can pair with the invitation, within five minutes.
    func invite() {
        guard !stopping, !undecided, !inviting, invitation.isEmpty else { return }
        problem = ""
        inviting = true
        if wanted.isEmpty { remember([.mac]) }
        if active && !address.isEmpty { send("invite"); return }
        failures = 0
        open()
    }

    private func rest() {
        if rests && active && !stopping && !inviting && invitation.isEmpty && !paired() { stop() }
    }

    /// The network may not be up yet after a restart, and the service can end by itself.
    private func again() {
        guard paired() || inviting, !undecided, retry == nil else { return }
        failures += 1
        let wait = min(5 * failures, 60)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            self?.retry = nil
            if let self, !self.active || !self.wanted.isSubset(of: self.sharing) { if self.inviting { self.open() } else { self.resume() } }
        }
    }

    /// Paired Macs' tests run in a new VM, or on this Mac's own desktop. Their apps always open on the desktop.
    func testInVM(_ on: Bool) {
        do {
            try (on ? RelayDestination.tart : .mac).save()
            let next = on ? wanted.union([.mac, .tart]) : [.mac]
            remember(next)
            if active { problem = ""; share(next) }
        } catch { problem = error.localizedDescription }
    }

    private func share(_ next: Set<RelayDestination>) {
        sharing = next
        send("share", id: next.map(\.rawValue).sorted().joined(separator: ","))
    }

    func start(environment: RelayDestination) {
        guard !stopping else { return }
        if active { problem = ""; share(sharing.union([environment])); return }
        guard let host = RunnerDiscovery.hostname else { problem = "Set a local hostname in System Settings → Sharing."; return }
        do { launch(host: host, args: ["-IB", try RunnerDiscovery.script().path, environment == .tart ? "_tart_host" : "_host", host], interface: 0)
            if active { sharing = [environment] }
        }
        catch { problem = String(describing: error) }
    }

    func launch(host: String, args: [String], interface: UInt32) {
        guard helper == nil else { return }
        problem = ""
        do {
            let process = Process()
            let control = Pipe(), messages = Pipe(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = args
            process.standardInput = control
            process.standardOutput = messages
            process.standardError = errors
            process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                   "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
            try process.run()
            helper = process
            _ = fcntl(control.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            input = control.fileHandleForWriting
            active = true
            // FileHandle.bytes may wait for a full buffer on a pipe. Deliver
            // each short status line immediately and leave AppKit responsive.
            let stream = messages.fileHandleForReading
            let diagnostics = errors.fileHandleForReading
            DispatchQueue.global(qos: .utility).async { [weak self] in
                var pending = Data()
                while true {
                    let block = stream.availableData
                    if block.isEmpty { break }
                    pending.append(block)
                    while let end = pending.firstIndex(of: 10) {
                        let line = pending[..<end]
                        pending.removeSubrange(...end)
                        let update = try? JSONDecoder().decode(Update.self, from: line)
                        DispatchQueue.main.async { [weak self] in
                            if let update {
                                self?.receive(update, host: host, interface: interface)
                            } else {
                                self?.problem = "Couldn’t read runner status."
                                self?.stop()
                            }
                        }
                    }
                }
                let detail = (try? diagnostics.readToEnd()).map { String(decoding: $0, as: UTF8.self) } ?? ""
                DispatchQueue.main.async { [weak self] in self?.ended(detail) }
            }
        } catch { problem = String(describing: error) }
    }

    private func receive(_ update: Update, host: String, interface: UInt32) {
        guard !stopping else { return }
        if address.isEmpty {
            do {
                service.error = { [weak self] code in
                    self?.problem = "Bonjour unavailable (\(code)). Check Local Network access."
                    self?.stop()
                }
                try service.start(host: host, port: update.port, pin: update.pin, interface: interface)
                address = "\(host):\(update.port)"
                failures = 0
                describe()
                if inviting { send("invite") }
                assertion = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled],
                                                                   reason: "Hosting Mac Build Tools tests")
            } catch {
                problem = String(describing: error)
                stop()
                return
            }
        }
        clients = update.clients
        if let engines = update.engines { confirmed = Set(engines.compactMap(RelayDestination.init)) }
        if let text = update.problem {
            problem = text
            sharing = confirmed
            if !wanted.isSubset(of: sharing) { again() }
        }
        if update.applied == true { sharing = confirmed; remember(confirmed) }
        if update.update == true { self.update() }
        if let display = DisplayPolicy.allCases.first(where: { $0.key == update.display }) { setDisplay(display) }
        if update.expired == true { clearInvitation() }
        if let value = update.invitation {
            clearInvitation()
            inviting = false
            invitation = value
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                self?.clearInvitation()
                self?.rest()
            }
        }
        rest()
    }

    func copyInvitation() {
        guard !invitation.isEmpty else { return }
        let board = NSPasteboard.general
        board.clearContents()
        copied = board.setString(invitation, forType: .string)
        clipboard = board.changeCount
    }

    func clearInvitation() {
        expiry?.cancel()
        expiry = nil
        if let clipboard, NSPasteboard.general.changeCount == clipboard {
            NSPasteboard.general.clearContents()
        }
        clipboard = nil
        copied = false
        invitation = ""
    }

    func send(_ action: String, id: String = "") {
        guard let input else { return }
        do {
            var data = try JSONEncoder().encode(["action": action, "id": id])
            data.append(10)
            try input.write(contentsOf: data)
        } catch {
            problem = "Runner unavailable."
            stop()
        }
    }

    func describe() {
        guard input != nil, let data = try? JSONEncoder().encode(about()) else { return }
        send("app", id: String(decoding: data, as: UTF8.self))
    }

    func stop() {
        guard active else { return }
        stopping = true
        inviting = false
        sharing = []
        confirmed = []
        service.stop()
        clearInvitation()
        try? input?.close()
        input = nil
    }

    private func ended(_ detail: String) {
        let failed = !stopping || !problem.isEmpty, asked = inviting
        if !stopping { problem = detail.isEmpty ? "The runner stopped." : String(detail.prefix(350)) }
        stop()
        if let assertion { ProcessInfo.processInfo.endActivity(assertion) }
        assertion = nil
        helper = nil
        clients = []
        address = ""
        active = false
        stopping = false
        // An invitation that could not be made is asked for again by the person.
        if failed { inviting = false; if !asked || paired() { again() } }
    }
}
