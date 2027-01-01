import AppKit
import Foundation
import Testing
@testable import MacBuildTools

@Test func inputIsReadAsSentAndAimedInsideThePicture() throws {
    let input = AppInput(kind: .down, x: 0.5, y: 0.25, button: 1, clicks: 2, flags: 7)
    #expect(try JSONDecoder().decode(AppInput.self, from: JSONEncoder().encode(input)) == input)
    #expect(try JSONDecoder().decode(AppInput.self, from: Data(#"{"kind":"release"}"#.utf8)) == AppInput(kind: .release))
    #expect(throws: (any Error).self) { try JSONDecoder().decode(AppInput.self, from: Data(#"{"kind":"open"}"#.utf8)) }
    let area = CGRect(x: 100, y: 50, width: 400, height: 200)
    #expect(AppInputPoster.point(input, in: area) == CGPoint(x: 300, y: 100))
    #expect(AppInputPoster.point(AppInput(kind: .down, x: 1.2), in: area) == nil && AppInputPoster.point(input, in: .null) == nil)
}

@MainActor @Test func aClickOnThePictureIsSentByItsPlaceThere() throws {
    let view = AppInputView.Surface(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
    let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = view
    var sent: [AppInput] = []
    view.send = { sent.append($0) }
    func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 50, y: 75), modifierFlags: .shift, timestamp: 1, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
    }
    view.mouseDown(with: try mouse(.leftMouseDown))
    view.rightMouseUp(with: try mouse(.rightMouseUp))
    #expect(sent.map(\.kind) == [.down, .up] && sent.map(\.button) == [0, 1] && sent[0].clicks == 2)
    #expect(sent[0].x == 0.25 && sent[0].y == 0.25 && sent[0].flags == NSEvent.ModifierFlags.shift.rawValue)
    func key(_ text: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                      characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 40))
    }
    sent = []
    #expect(view.performKeyEquivalent(with: try key("k")) && sent.map(\.kind) == [.keyDown, .keyUp])
    #expect(!view.performKeyEquivalent(with: try key("q")) && sent.count == 2)
}
