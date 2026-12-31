import SwiftUI

/// The Macs a test can start from. Tests only ever run in a copy.
struct VMImage: Identifiable, Decodable, Equatable, Sendable {
    let name: String
    let path: String
    let bytes: Int64
    let ios: Bool
    /// Used for macOS tests.
    let mac: Bool
    let iosTests: Bool
    var xcode: String?
    /// Seconds since 1970.
    var added: Double?
    var id: String { name }

    var title: String {
        switch name {
        case "readonly.nosync": "macOS"
        case "iOS.nosync": "macOS and iOS"
        default: name.hasSuffix(".nosync") ? String(name.dropLast(7)) : name
        }
    }
    var use: String {
        mac && iosTests ? "All tests" : mac ? "macOS tests" : iosTests ? "iOS tests" : "Not used"
    }
}

@MainActor
final class VMImages: ObservableObject {
    @Published private(set) var images: [VMImage] = []
    @Published private(set) var pictures: [String: NSImage] = [:]
    @Published private(set) var adding = false
    @Published private(set) var loaded = false
    /// Where the images are kept. There is none until the person chooses one.
    @Published private(set) var folder: URL?
    @Published var problem = ""
    /// The image on the screen and in the side pane.
    @Published var current: String?
    private let console = Console()

    init() {}

    /// Fixed content for layout tests.
    init(images: [VMImage], folder: URL? = URL(fileURLWithPath: "/Volumes/VMs")) {
        self.images = images
        self.folder = folder
        loaded = true
    }

    private func run(_ arguments: [String]) async -> String? {
        // Each takes a moment. Wait for the one before.
        while console.running { for await running in console.$running.values where !running { break } }
        console.start(["vm"] + arguments, cwd: .temporaryDirectory)
        for await running in console.$running.values where !running { break }
        if console.passed == true { return console.text }
        if console.passed == false {
            let lines = console.text.split(separator: "\n")
            problem = lines.last.map { String($0.prefix(300)) } ?? "The VM command failed."
        }
        return nil
    }

    func load() async {
        guard toolURL.lastPathComponent == "MacBuildTools", let text = await run(["images"]) else { return }
        guard let next = try? JSONDecoder().decode([VMImage].self, from: Data(text.utf8)) else {
            problem = "Could not read the VM images."
            return
        }
        images = next
        folder = GuestDisk.library()
        pictures = Dictionary(next.compactMap { image in VMPreview.load(image).map { (image.name, $0) } }) { first, _ in first }
        loaded = true
    }

    /// Waits for the desktop of an image that has no picture yet.
    func takePicture(of image: VMImage, on mac: IsolatedMac) async {
        guard pictures[image.name] == nil else { return }
        var seen = 0
        while !Task.isCancelled, mac.machine != nil {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let screen = mac.screen, let shot = VMPreview.capture(screen), VMPreview.showsDesktop(shot) else {
                seen = 0
                continue
            }
            seen += 1
            // The wallpaper comes before the menu bar and the Dock.
            guard seen == 3 else { continue }
            do { try VMPreview.save(shot, for: image.name) } catch { return }
            pictures[image.name] = VMPreview.load(image)
            return
        }
    }

    func use(_ image: VMImage) async {
        problem = ""
        if await run(["use-image", image.name]) != nil { await load() }
    }

    /// Asks where VM images are kept, and answers whether there is a folder now.
    @discardableResult func chooseFolder() async -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        panel.message = "Choose where to keep VM images. Each can take 90 GB or more. Images already in another folder stay there."
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let chosen = panel.url else { return false }
        problem = ""
        guard await run(["folder", chosen.path]) != nil else { return false }
        current = nil
        await load()
        return folder != nil
    }

    func add() async {
        if folder == nil { guard await chooseFolder() else { return } }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.prompt = "Add Image"
        panel.message = "Choose the folder of a shut-down Tart Mac with Xcode. The original stays as it is."
        let tart = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tart/vms")
        if FileManager.default.fileExists(atPath: tart.path) { panel.directoryURL = tart }
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        problem = ""
        adding = true
        _ = await run(["add-image", folder.path])
        await load()
        adding = false
    }
}

/// The images to choose from, in the side pane.
struct VMImageList: View {
    @ObservedObject var library: VMImages
    let selected: VMImage?
    /// The chosen image decides whether tests can run here.
    let changed: () -> Void
    let locked: Bool
    let open: (VMImage) -> Void
    @State private var hovered: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionTitle("VM images")
                Spacer()
                if library.adding { ProgressView().controlSize(.small) }
                Button("Add") { Task { await library.add(); changed() } }.controlSize(.small).disabled(library.adding)
                    .help("Add a Tart Mac").accessibilityLabel("Add image")
            }
            if !library.problem.isEmpty {
                Text(library.problem).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 2) { ForEach(library.images) { row($0) } }.padding(.horizontal, -8)
            if let folder = library.folder {
                HStack {
                    Text((folder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(folder.path)
                    Spacer(minLength: 8)
                    Button("Change…") { Task { if await library.chooseFolder() { changed() } } }.controlSize(.small).disabled(locked || library.adding)
                }.font(.callout).foregroundStyle(.secondary)
            }
        }
        .task { await library.load() }
    }

    private func row(_ image: VMImage) -> some View {
        let chosen = image == selected
        return HStack(spacing: 10) {
            Button { open(image) } label: {
                VMPicture(image: image, picture: library.pictures[image.name], small: true)
                    .overlay { if hovered == image.id { Color.black.opacity(0.35).overlay { Image(systemName: "play.fill").foregroundStyle(.white) } } }
                    .frame(width: 56, height: 36).clipShape(.rect(cornerRadius: 5)).contentShape(Rectangle())
            }.buttonStyle(.plain).onHover { hovered = $0 ? image.id : nil }
                .help("Run a private copy here").accessibilityLabel("Run \(image.title)")
            Button { library.current = image.id } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(image.title).fontWeight(chosen ? .semibold : .regular).truncationMode(.middle)
                        Text(image.use).font(.callout).foregroundStyle(.secondary)
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
        }
        .padding(8).background(chosen ? Color.primary.opacity(0.07) : .clear, in: .rect(cornerRadius: 8))
        .contextMenu {
            Button("Run") { open(image) }
            Button("Use for macOS Tests") { Task { await library.use(image); changed() } }.disabled(image.mac || locked)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: image.path)]) }
        }
    }
}

/// The image's desktop, or a dark screen until it has run once.
struct VMPicture: View {
    let image: VMImage?
    let picture: NSImage?
    var small = false

    var body: some View {
        Color.clear.overlay(alignment: .top) {
            if let picture {
                Image(nsImage: picture).resizable().interpolation(.high).scaledToFill()
            } else {
                LinearGradient(colors: [Color(white: 0.17), Color(white: 0.09)], startPoint: .top, endPoint: .bottom)
                    .overlay { if small { Image(systemName: image?.ios == true ? "iphone" : "desktopcomputer").foregroundStyle(.white.opacity(0.5)) } }
            }
        }.clipped()
    }
}

/// The virtual Mac's screen: its picture until it runs, then the Mac itself in the same place.
struct VMScreen: View {
    @ObservedObject var mac: IsolatedMac
    @ObservedObject var library: VMImages
    let image: VMImage?
    var changed: () -> Void = {}
    let open: (VMImage) -> Void
    @State private var error: String?
    @State private var hovered = false

    var body: some View {
        VStack(spacing: 0) {
            if let machine = mac.machine {
                GuestDisplay(machine: machine, resolution: .automatic, error: $error, kept: mac.screen).background(.black)
                    .task { if let image { await library.takePicture(of: image, on: mac) } }
                if let error { Text(error).foregroundStyle(.secondary).padding(8) }
            } else if let image {
                ZStack {
                    VMPicture(image: image, picture: library.pictures[image.name])
                    Color.black.opacity(mac.busy ? 0.55 : hovered ? 0.1 : 0.25)
                    if mac.busy { starting } else { play(image) }
                }
            } else if library.loaded && library.folder == nil {
                Hero(title: "Where should VM images go?", detail: "Choose a folder on this Mac’s own disk. Each image can take 90 GB or more.", scrolls: false) { ScreenArt(tart: true) } actions: {
                    Button("Choose Folder…") { Task { if await library.chooseFolder() { changed() } } }.controlSize(.large)
                }
            } else if library.loaded {
                Hero(title: "No images yet", detail: "Add a Tart Mac that has Xcode.", scrolls: false) { ScreenArt(tart: true) } actions: {}
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var starting: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large)
            Text(mac.message == IsolatedMac.deleted ? "Deleting this copy…" : mac.message ?? "Starting macOS…").foregroundStyle(.white.opacity(0.85))
        }.environment(\.colorScheme, .dark)
    }

    private func play(_ image: VMImage) -> some View {
        Button { open(image) } label: {
            VStack(spacing: 14) {
                Image(systemName: "play.fill").font(.system(size: 30)).foregroundStyle(.white).offset(x: 2)
                    .frame(width: 84, height: 84).background(.black.opacity(hovered ? 0.6 : 0.45), in: .circle)
                    .overlay(Circle().strokeBorder(.white.opacity(0.35)))
                Text(image.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).shadow(color: .black.opacity(0.6), radius: 4)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
            .accessibilityLabel("Run \(image.title)").help("Run a private copy here")
    }
}

/// What the side pane says about an image, and about its copy while one runs.
struct VMInfo: View {
    let image: VMImage
    @ObservedObject var mac: IsolatedMac
    let locked: Bool
    let use: () -> Void
    @State private var changes: Int64?

    private var running: Bool { mac.machine != nil && mac.base?.path == image.path }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionTitle(image.title).lineLimit(1).truncationMode(.middle).padding(.bottom, 8)
            if running {
                if let started = mac.activity?.started {
                    line("Running for") { Text(started, style: .timer).monospacedDigit() }
                }
                line("Memory") { Text("\(mac.memorySize >> 30) GB") }
                line("Changes") { Text(changes.map(size) ?? "…").monospacedDigit() }
                Divider().padding(.vertical, 10)
            }
            line("Used for") { Text(image.use) }
            if let xcode = image.xcode { line("Xcode") { Text(xcode) } }
            line("Simulators") { Text(image.ios ? "iOS" : "None") }
            line("Size") { Text(size(image.bytes)) }
            if let added = image.added {
                line("Added") { Text(Date(timeIntervalSince1970: added), format: .dateTime.day().month().year()) }
            }
            HStack {
                if !image.mac && !image.iosTests { Button("Use for macOS Tests", action: use).disabled(locked) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: image.path)]) }
            }.controlSize(.small).padding(.top, 12)
            Text(running ? "Changes are deleted when it stops. The image stays as it is."
                 : "Everything in the VM is erased after each run. Only the results are kept.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 14)
        }
        .task(id: running) {
            changes = nil
            guard running, let root = mac.disk?.root else { return }
            while !Task.isCancelled {
                let bytes = await Task.detached(priority: .utility) { SessionUsage.storage(in: root)?.privateBytes }.value
                guard !Task.isCancelled else { return }
                changes = bytes
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func line(_ name: String, @ViewBuilder value: () -> some View) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            value()
        }.lineLimit(1).padding(.vertical, 4).accessibilityElement(children: .combine)
    }
}
