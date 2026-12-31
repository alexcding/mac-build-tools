import AppKit
import SwiftUI

/// Size of the desktop's coordinate space, independent of the Mac's monitors.
enum ViewerResolution: Int, CaseIterable, Identifiable {
    case automatic, compact, hd, wide, large, fullHD, retina
    var id: Self { self }
    var size: CGSize? {
        switch self {
        case .automatic: nil
        case .compact: CGSize(width: 1024, height: 768)
        case .hd: CGSize(width: 1280, height: 720)
        case .wide: CGSize(width: 1440, height: 900)
        case .large: CGSize(width: 1680, height: 1050)
        case .fullHD: CGSize(width: 1920, height: 1080)
        case .retina: CGSize(width: 2560, height: 1440)
        }
    }
    var title: String {
        guard let size else { return "Fit Window" }
        return "\(Int(size.width)) × \(Int(size.height))"
    }

    func layout(in available: CGSize) -> (size: CGSize, scale: CGFloat) {
        guard let size else { return (available, 1) }
        return (size, min(available.width / size.width, available.height / size.height))
    }
}

struct ViewerControls: View {
    @ObservedObject var desktop: VirtualDesktop
    var dismiss: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Menu {
                Picker("Resolution", selection: $desktop.resolution) {
                    ForEach(ViewerResolution.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }.pickerStyle(.inline)
            } label: {
                Label(desktop.resolution.title, systemImage: "display")
            }.fixedSize().help("Desktop resolution").accessibilityLabel("Desktop resolution")
            FullScreenButton(isFullScreen: desktop.isFullScreen) {
                dismiss()
                desktop.toggleFullScreen()
            }
        }
    }
}

extension NSWindow {
    func configureViewer() {
        styleMask.formUnion([.titled, .resizable, .closable, .miniaturizable])
        collectionBehavior.subtract([.fullScreenAuxiliary, .fullScreenNone])
        collectionBehavior.insert(.fullScreenPrimary)
    }

    // Background previews launch as accessories. Only promote the app on
    // an explicit user action, after a menu or popover has dismissed.
    func toggleViewerFullScreen() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
            self.showSession()
            DispatchQueue.main.async { [weak self] in self?.toggleFullScreen(nil) }
        }
    }
}
