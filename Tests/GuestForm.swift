// Compiled with the sample form in a disposable Mac by test_guest_ui.py.
import AppKit

@main @MainActor
struct GuestForm {
    static func main() throws {
        guard ProcessInfo.processInfo.environment["TESTRELAY_VM"] == "1" else { exit(3) }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let menu = NSMenu()
        menu.addItem(withTitle: "Guest Form", action: nil, keyEquivalent: "").submenu = NSMenu(title: "Guest Form")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        app.mainMenu = menu
        let form = ProbeForm(frame: NSRect(x: 0, y: 0, width: 440, height: 238))
        form.phrase.stringValue = "Replace me"
        let window = NSWindow(contentRect: form.bounds, styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "TestRelay guest input check"
        window.contentView = form
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate()
        let points = [form.phrase as NSView, form.confirm as NSView].map { view in
            let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
            return [Int(rect.midX), Int(900 - rect.midY)]
        }
        try JSONEncoder().encode(points).write(to: URL(fileURLWithPath: "points.json"), options: .atomic)
        Task { @MainActor in
            do {
                var previous = ""
                while true {
                    try await Task.sleep(for: .milliseconds(50))
                    let result = form.result.stringValue
                    if result != previous {
                        try result.write(toFile: "result.txt", atomically: true, encoding: .utf8)
                        previous = result
                    }
                }
            } catch {
                print(error)
                exit(1)
            }
        }
        withExtendedLifetime(window) { app.run() }
    }
}
