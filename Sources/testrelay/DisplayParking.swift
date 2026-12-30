import AppKit

/// Quartz coordinates, with y increasing downwards. Touch the actual
/// outermost display at its top-right corner, never along a shared edge.
struct DisplayParking {
    let hosts: [CGDirectDisplayID: CGRect]
    let destination: CGRect

    init?(hosts: [CGDirectDisplayID: CGRect], size: CGSize) {
        guard !hosts.keys.contains(0), hosts.values.allSatisfy({ !$0.isEmpty && !$0.isInfinite }),
              let outside = hosts.values.max(by: {
                  $0.maxX == $1.maxX ? $0.minY > $1.minY : $0.maxX < $1.maxX
              }), size.width > 0, size.height > 0 else { return nil }
        self.hosts = hosts
        destination = CGRect(x: outside.maxX, y: outside.minY - size.height, width: size.width, height: size.height)
    }

    func matches(_ id: CGDirectDisplayID, layout: [CGDirectDisplayID: CGRect]) -> Bool {
        guard id != 0, hosts[id] == nil, layout[id] == destination,
              layout.count == hosts.count + 1 else { return false }
        return hosts.allSatisfy { layout[$0.key] == $0.value }
    }

    static func layout() -> [CGDirectDisplayID: CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 64)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count < ids.count else { return [:] }
        return Dictionary(uniqueKeysWithValues: ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) })
    }

    /// Only issue an origin change for the newly created display. The
    /// caller checks the actual layout again after WindowServer settles.
    func apply(to id: CGDirectDisplayID) throws {
        let current = Self.layout()
        guard DisplayTarget.allowed(id, previous: Set(hosts.keys), main: CGMainDisplayID(),
                                    mirrored: CGDisplayIsInMirrorSet(id) != 0),
              current[id]?.size == destination.size, current.count == hosts.count + 1,
              hosts.allSatisfy({ current[$0.key] == $0.value }),
              let x = Int32(exactly: destination.minX), let y = Int32(exactly: destination.minY)
        else { throw Failure("Display layout changed before the app could start.") }
        if current[id] == destination { return }
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else {
            throw Failure("Could not begin virtual monitor placement.")
        }
        guard CGConfigureDisplayOrigin(configuration, id, x, y) == .success else {
            CGCancelDisplayConfiguration(configuration)
            throw Failure("Could not position the virtual monitor.")
        }
        guard CGCompleteDisplayConfiguration(configuration, .forSession) == .success else {
            throw Failure("macOS declined the virtual monitor position.")
        }
    }
}

/// Record activation notifications too, so a quick focus switch and return
/// between two assertions cannot pass as an uninterrupted run.
@MainActor
final class ForegroundCheck: NSObject {
    private let initialPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
    private let initialPoint = CGEvent(source: nil)?.location
    private let hostBounds = Array(DisplayParking.layout().values)
    private var leftHost = false
    private var switched = false
    private(set) var moved = false
    private var sampler: Task<Void, Never>?

    override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        sampler = Task { [weak self] in
            while self != nil, !Task.isCancelled {
                self?.sample()
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    @objc private func activated(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.processIdentifier != initialPID { switched = true }
    }

    private func sample() {
        if initialPID == nil || initialPID != NSWorkspace.shared.frontmostApplication?.processIdentifier { switched = true }
        guard let point = CGEvent(source: nil)?.location,
              hostBounds.contains(where: { $0.contains(point) }) else { leftHost = true; return }
        if initialPoint != point { moved = true }
    }

    func validate() throws {
        sample()
        guard !switched else { throw Failure("Foreground app changed during the trial. Stopping.") }
        guard !leftHost else { throw Failure("Pointer left the original displays during the trial. Stopping.") }
    }
}
