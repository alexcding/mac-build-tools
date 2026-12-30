import AppKit
import TestRelayKit

@MainActor
final class DemoPanel: NSView {
    let input = NSTextField(string: "")
    let output = NSTextField(labelWithString: "Waiting for input")
    let button = NSButton(title: "Confirm", target: nil, action: nil)

    init(frame: NSRect, title text: String = "Offscreen input test") {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        let title = NSTextField(labelWithString: text)
        title.font = .systemFont(ofSize: 23, weight: .semibold)
        title.frame = NSRect(x: 36, y: 180, width: 370, height: 30)
        input.placeholderString = "Type a message"
        input.frame = NSRect(x: 36, y: 118, width: 240, height: 28)
        button.frame = NSRect(x: 286, y: 114, width: 110, height: 36)
        button.target = self
        button.action = #selector(confirm)
        output.frame = NSRect(x: 36, y: 54, width: 360, height: 26)
        for view in [title, input, button, output] { addSubview(view) }
    }

    required init?(coder: NSCoder) { nil }

    @objc private func confirm() { output.stringValue = "Received \(input.stringValue)" }
}

@MainActor
func offscreenDemo() throws {
    guard ProcessInfo.processInfo.environment["TESTRELAY_FRAME"] != nil else {
        throw Failure("Start with testrelay demo.")
    }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let panel = DemoPanel(frame: NSRect(x: 0, y: 0, width: 430, height: 250))
    let view = try OffscreenView(panel)
    try view.publish()
    report("Testing a detached AppKit view. Select this session in the menu bar for a preview.")
    for index in 1...3 {
        panel.input.stringValue = ""
        try view.click(x: 73, y: 118)
        let message = "Test \(index)"
        for character in message {
            try view.type(String(character))
            try view.publish()
            Thread.sleep(forTimeInterval: 0.23)
        }
        try view.click(x: 342, y: 118)
        guard panel.output.stringValue == "Received \(message)", panel.window == nil else {
            throw Failure("Input check failed.")
        }
        try view.publish()
        report(panel.output.stringValue)
        Thread.sleep(forTimeInterval: 1.8)
    }
}
