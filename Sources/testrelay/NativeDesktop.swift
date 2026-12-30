import AppKit
import ImageIO
import SwiftUI

// The desktop is one normal window. Its tools are views, never host windows
// ordered onto another screen. Opening a tool cannot change the display layout.
enum DesktopTool: String, CaseIterable, Identifiable {
    case files = "Files", shell = "Shell", browser = "Browser", test = "Test App", automation = "Automation"
    var id: Self { self }

    var minimum: CGSize {
        switch self {
        case .files: CGSize(width: 496, height: 355)
        case .shell: CGSize(width: 405, height: 364)
        case .browser: CGSize(width: 480, height: 340)
        case .test: CGSize(width: 440, height: 320)
        case .automation: CGSize(width: 360, height: 260)
        }
    }

    func initial(in area: CGSize) -> CGRect {
        switch self {
        case .files: CGRect(x: 54, y: 48, width: 605, height: 400)
        case .shell: CGRect(x: area.width - 620, y: area.height - 430, width: 540, height: 392)
        case .browser: CGRect(x: 120, y: 32, width: 840, height: 540)
        case .test: CGRect(x: (area.width - 480) / 2, y: (area.height - 344) / 2, width: 480, height: 344)
        case .automation: CGRect(x: (area.width - 610) / 2, y: (area.height - 430) / 2, width: 610, height: 430)
        }
    }
}

struct DesktopLayout {
    private(set) var order: [DesktopTool]
    init(initial: DesktopTool = .files) { order = [initial] }
    private(set) var minimized: Set<DesktopTool> = []
    private(set) var zoomed: Set<DesktopTool> = []
    private var frames: [DesktopTool: CGRect] = [:]
    var front: DesktopTool? { order.last { !minimized.contains($0) } }

    mutating func show(_ tool: DesktopTool) {
        guard tool != front else { return }
        minimized.remove(tool)
        order.removeAll { $0 == tool }
        order.append(tool)
    }

    mutating func close(_ tool: DesktopTool) {
        order.removeAll { $0 == tool }
        minimized.remove(tool)
        zoomed.remove(tool)
        frames[tool] = nil
    }

    mutating func minimize(_ tool: DesktopTool) { minimized.insert(tool) }

    mutating func zoom(_ tool: DesktopTool) {
        show(tool)
        if !zoomed.insert(tool).inserted { zoomed.remove(tool) }
    }

    static func fit(_ rect: CGRect, tool: DesktopTool, in area: CGSize) -> CGRect {
        let width = min(area.width, max(tool.minimum.width, rect.size.width))
        let height = min(area.height, max(tool.minimum.height, rect.size.height))
        return CGRect(x: min(max(0, rect.origin.x), area.width - width),
                      y: min(max(0, rect.origin.y), area.height - height), width: width, height: height)
    }

    func frame(_ tool: DesktopTool, in area: CGSize) -> CGRect {
        if zoomed.contains(tool) { return CGRect(origin: .zero, size: area) }
        return Self.fit(frames[tool] ?? tool.initial(in: area), tool: tool, in: area)
    }

    mutating func setFrame(_ rect: CGRect, for tool: DesktopTool, in area: CGSize) {
        guard !zoomed.contains(tool) else { return }
        frames[tool] = Self.fit(rect, tool: tool, in: area)
    }
}

private enum DesktopArt {
    // Only use a system-provided wallpaper. A person's wallpaper can be a private photo.
    static let wallpaper: CGImage? = {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 2200,
                                         kCGImageSourceCreateThumbnailWithTransform: true]
        for name in ["Sonoma", "Mac Blue", "iMac Blue"] {
            let url = URL(fileURLWithPath: "/System/Library/Desktop Pictures/" + name + ".heic")
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) { return image }
        }
        return nil
    }()

    @MainActor static let icons: [DesktopTool: NSImage] = [
        .files: NSWorkspace.shared.icon(forFile: "/System/Library/CoreServices/Finder.app"),
        .shell: NSWorkspace.shared.icon(forFile: "/System/Applications/Utilities/Terminal.app"),
        .browser: NSWorkspace.shared.icon(forFile: URL(fileURLWithPath: "/Applications/Safari.app").resolvingSymlinksInPath().path),
        .test: NSApp.applicationIconImage,
        .automation: NSWorkspace.shared.icon(forFile: "/System/Applications/Automator.app")
    ]
    @MainActor static let folder = NSWorkspace.shared.icon(for: .folder)
    @MainActor static let trash = NSImage(named: NSImage.trashEmptyName)
    @MainActor static let downloads = NSImage(contentsOfFile:
        "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/DownloadsFolder.icns") ?? folder
}

struct NativeDesktopView: View {
    @ObservedObject var model: VirtualDesktop

    var body: some View {
        VStack(spacing: 0) {
            if let desktop = model.files {
                GeometryReader { proxy in
                    let fit = model.resolution.layout(in: proxy.size)
                    DesktopCanvas(desktop: desktop).id(desktop.id)
                        .frame(width: fit.size.width, height: fit.size.height)
                        .scaleEffect(fit.scale)
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                }.background(Color.black).clipped()
                Divider()
                HStack(spacing: 14) {
                    Label("Viewer only", systemImage: "macwindow")
                        .help("No extra monitor. Scripts still run as your Mac user.")
                    Spacer(minLength: 0)
                    DesktopUsage(desktop: desktop)
                    Divider().frame(height: 18)
                    Button("Stop & delete") { model.stopApp() }
                    ViewerControls(desktop: model)
                }.padding(.horizontal, 14).frame(height: 46)
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "desktopcomputer").font(.largeTitle)
                    Text(model.status).multilineTextAlignment(.center)
                    Button("Start desktop") { model.startEmbedded() }.buttonStyle(.borderedProminent)
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(minWidth: 720, minHeight: 550)
    }
}

private struct DesktopUsage: View {
    @ObservedObject var desktop: DesktopWorkspace
    var body: some View { UsageLabels(job: desktop.activity) }
}

struct DesktopCanvas: View {
    let desktop: DesktopWorkspace
    @State private var layout: DesktopLayout

    init(desktop: DesktopWorkspace) {
        self.desktop = desktop
        _layout = State(initialValue: DesktopLayout(initial: desktop.console.unitTest ? .automation : .files))
    }

    @State private var desktopItems: [SessionFiles.Item] = []
    @State private var revision = 0
    @State private var watcher: DispatchSourceFileSystemObject?
    private var desktopFolder: URL { desktop.workspace.root.appendingPathComponent("home/Desktop") }

    var body: some View {
        GeometryReader { proxy in
            let area = CGSize(width: proxy.size.width, height: max(0, proxy.size.height - 86))
            ZStack(alignment: .topLeading) {
                wallpaper
                    .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                    .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
                shortcuts.frame(width: area.width, height: area.height, alignment: .topTrailing)
                ForEach(layout.order) { tool in
                    DesktopPane(tool: tool, area: area, layout: $layout) {
                        contents(of: tool)
                    }
                    .opacity(layout.minimized.contains(tool) ? 0 : 1)
                    .allowsHitTesting(!layout.minimized.contains(tool))
                    .accessibilityHidden(layout.minimized.contains(tool))
                    .disabled(layout.minimized.contains(tool))
                    .zIndex(Double((layout.order.firstIndex(of: tool) ?? 0) + 1))
                }
                dock.frame(width: proxy.size.width, height: proxy.size.height, alignment: .bottom)
                    .zIndex(10)
            }.coordinateSpace(name: "desktop").clipped()
        }
        .onAppear { watchDesktop() }
        .onReceive(desktop.automation.$count) { if $0 == 1 { layout.show(.automation) } }
        .onDisappear { watcher?.cancel(); watcher = nil }
        .task(id: revision) {
            let next = try? await SessionFiles.contents(of: desktopFolder, root: desktop.workspace.root)
            if !Task.isCancelled { desktopItems = (next ?? []).filter { !$0.name.hasPrefix(".") } }
        }
    }

    @ViewBuilder private var wallpaper: some View {
        if let image = DesktopArt.wallpaper {
            Image(decorative: image, scale: 1).resizable().scaledToFill()
        } else {
            LinearGradient(colors: [.indigo, .blue, .teal], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    private func open(_ place: DesktopLocation) {
        desktop.browse(desktop.workspace.root.appendingPathComponent(place.rawValue, isDirectory: true))
        layout.show(.files)
    }

    private func watchDesktop() {
        watcher?.cancel()
        let fd = Darwin.open(desktopFolder.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_DIRECTORY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { revision += 1 }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        watcher = source
    }

    private var shortcuts: some View {
        ScrollView {
            VStack(spacing: 12) {
                folderIcon(.project)
                folderIcon(.home)
                ForEach(desktopItems) { item in
                    Button {
                        if item.kind == .folder { desktop.browse(item.url) }
                        else { desktop.browse(desktopFolder, item: item) }
                        layout.show(.files)
                    } label: {
                        shortcut(item.name, image: item.kind == .folder ? DesktopArt.folder : NSWorkspace.shared.icon(for: .data))
                    }.disabled(item.kind == .link || item.kind == .other)
                }
            }.padding(.top, 18)
        }.scrollIndicators(.hidden).frame(width: 110).buttonStyle(.plain)
    }

    private func folderIcon(_ place: DesktopLocation) -> some View {
        Button { open(place) } label: { shortcut(place.title, image: DesktopArt.folder) }
            .accessibilityLabel("Open " + place.title)
    }

    private func shortcut(_ name: String, image: NSImage) -> some View {
        VStack(spacing: 3) {
            Image(nsImage: image).resizable().frame(width: 54, height: 54)
            Text(name).font(.callout.weight(.semibold)).lineLimit(2).truncationMode(.middle)
                .multilineTextAlignment(.center).foregroundStyle(.white).shadow(color: .black, radius: 2)
        }.frame(width: 94).shadow(color: .black.opacity(0.25), radius: 3, y: 2).contentShape(Rectangle())
    }

    @ViewBuilder private func contents(of tool: DesktopTool) -> some View {
        switch tool {
        case .files:
            WorkspacePanel(desktop: desktop, part: .files) { layout.show(.shell) }
        case .shell:
            WorkspacePanel(desktop: desktop, part: .shell)
        case .browser:
            SessionBrowser()
        case .test:
            ProbeWindow(desktop: desktop)
        case .automation:
            AutomationWindow(desktop: desktop, frames: desktop.automation, console: desktop.console) {
                layout.show(.shell)
            }
        }
    }

    private var dock: some View {
        HStack(alignment: .center, spacing: 5) {
            ForEach(DesktopTool.allCases) { tool in
                DockButton(name: tool.rawValue, image: DesktopArt.icons[tool], running: layout.order.contains(tool)) {
                    layout.show(tool)
                }
            }
            DockButton(name: "Isolated Mac", image: nil, action: launchIsolatedMac)
            Divider().frame(height: 44).padding(.horizontal, 4)
            DockButton(name: "Downloads", image: DesktopArt.downloads) { open(.downloads) }
            DockButton(name: "Trash", image: DesktopArt.trash) { open(.trash) }
        }
        .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 3)
        .background(.ultraThinMaterial, in: .rect(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.42)))
        .shadow(color: .black.opacity(0.24), radius: 9, y: 3)
        .padding(.bottom, 8)
    }
}

private struct DockButton: View {
    let name: String
    let image: NSImage?
    var running = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Group {
                    if name == "Isolated Mac" {
                        Image(systemName: "macwindow").font(.system(size: 32, weight: .medium))
                            .foregroundStyle(.white).frame(width: 45, height: 45)
                            .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 11))
                    } else {
                        Image(nsImage: image ?? NSApp.applicationIconImage).resizable()
                    }
                }.frame(width: 53, height: 53).scaleEffect(hovering ? 1.13 : 1, anchor: .bottom)
                Circle().frame(width: 4, height: 4).opacity(running ? 0.8 : 0)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Dock " + name)
            .overlay(alignment: .top) {
                if hovering {
                    Text(name).font(.callout).fixedSize().padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule()).offset(y: -38).allowsHitTesting(false)
                }
            }
            .onHover { hovering = $0 }.animation(.easeOut(duration: 0.11), value: hovering)
    }
}

private struct DesktopPane<Content: View>: View {
    let tool: DesktopTool
    let area: CGSize
    @Binding var layout: DesktopLayout
    @ViewBuilder let content: () -> Content
    @GestureState private var moving: CGSize = .zero
    @GestureState private var resizing: CGSize = .zero
    @State private var hovered = false

    private var zoomed: Bool { layout.zoomed.contains(tool) }

    private func adjusted(move: CGSize = .zero, resize: CGSize = .zero) -> CGRect {
        var rect = layout.frame(tool, in: area)
        guard !zoomed else { return rect }
        rect.origin.x += move.width
        rect.origin.y += move.height
        rect.size.width = min(area.width - rect.minX, rect.width + resize.width)
        rect.size.height = min(area.height - rect.minY, rect.height + resize.height)
        return DesktopLayout.fit(rect, tool: tool, in: area)
    }

    var body: some View {
        let box = adjusted(move: moving, resize: resizing)
        VStack(spacing: 0) {
            chrome
            Divider()
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: box.width, height: box.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottomTrailing) {
            if !zoomed {
                Image(systemName: "arrow.down.right").font(.caption2).foregroundStyle(.tertiary)
                    .frame(width: 20, height: 20).contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .named("desktop"))
                        .updating($resizing) { drag, state, _ in state = drag.translation }
                        .onChanged { _ in bringForward() }
                        .onEnded { layout.setFrame(adjusted(resize: $0.translation), for: tool, in: area) })
            }
        }
        .clipShape(.rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.15)))
        .shadow(color: .black.opacity(layout.front == tool ? 0.30 : 0.16), radius: 16, y: 9)
        .position(x: box.midX, y: box.midY)
        .simultaneousGesture(TapGesture().onEnded { bringForward() })
    }

    private func bringForward() {
        if layout.minimized.contains(tool) || !layout.order.contains(tool) { return }
        layout.show(tool)
    }

    private var chrome: some View {
        ZStack {
            Text(tool.rawValue).font(.headline)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { layout.zoom(tool) }
                .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("desktop"))
                    .updating($moving) { drag, state, _ in state = drag.translation }
                    .onChanged { _ in bringForward() }
                    .onEnded { layout.setFrame(adjusted(move: $0.translation), for: tool, in: area) })
            HStack(spacing: 8) {
                control("Close", "xmark", .red) { layout.close(tool) }
                control("Minimize", "minus", .yellow) {
                    if layout.front == tool { NSApp.keyWindow?.makeFirstResponder(nil) }
                    layout.minimize(tool)
                }
                control("Zoom", "plus", .green) { layout.zoom(tool) }
            }.onHover { hovered = $0 }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 14)
        }.frame(height: 36)
    }

    private func control(_ title: String, _ symbol: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle().fill(color).overlay(Circle().strokeBorder(.black.opacity(0.08)))
                .overlay {
                    if hovered { Image(systemName: symbol).font(.system(size: 8, weight: .heavy)).foregroundStyle(.black.opacity(0.64)) }
                }
                .frame(width: 13, height: 13)
        }.buttonStyle(.plain).accessibilityLabel(title + " " + tool.rawValue).help(title)
    }
}
