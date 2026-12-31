import CoreGraphics
import Foundation
import Testing
@testable import MacBuildTools

@Test func backgroundMonitorRequiresExplicitOptIn() throws {
    #expect(try BackgroundRequest([]) == .preview)
    #expect(throws: Failure.self) { try BackgroundRequest(["--check"]) }
    #expect(throws: Failure.self) { try BackgroundRequest(["--script", "test.json"]) }
    #expect(try BackgroundRequest(["--virtual-display"]) == .virtualDisplay)
    #expect(try BackgroundRequest(["--virtual-display", "--check"]) == .check)
    #expect(try BackgroundRequest(["--virtual-display", "--script", "test.json"]) == .script("test.json"))
    #expect(throws: Failure.self) { try BackgroundRequest(["--virtual-display", "--check", "--script", "test.json"]) }
}

@Test func desktopRequiresNewIndependentScreen() {
    let old: Set<CGDirectDisplayID> = [1, 2]
    #expect(DisplayTarget.allowed(3, previous: old, main: 1, mirrored: false))
    #expect(!DisplayTarget.allowed(0, previous: old, main: 1, mirrored: false))
    #expect(!DisplayTarget.allowed(2, previous: old, main: 1, mirrored: false))
    #expect(!DisplayTarget.allowed(3, previous: old, main: 3, mirrored: false))
    #expect(!DisplayTarget.allowed(3, previous: old, main: 1, mirrored: true))
}

@Test func dashboardFitsDisplaysOnEitherSide() {
    let window = CGRect(x: 500, y: 100, width: 850, height: 640)
    for origin in [CGPoint(x: -1440, y: 300), CGPoint(x: 1920, y: -800)] {
        let display = CGRect(origin: origin, size: CGSize(width: 1440, height: 850))
        let frame = DisplayTarget.frame(for: window, in: display)
        #expect(display.contains(frame))
        #expect(frame.midX == display.midX && frame.midY == display.midY)
        #expect(frame.size == window.size)
    }
}

@Test func virtualDesktopScriptsRequireAssertionsAndWindowBounds() throws {
    let steps = Data(#"[{"action":"click","x":40,"y":20},{"action":"expect","x":5,"y":10,"value":"ok"}]"#.utf8)
    let script = try DesktopScript(app: nil, data: steps)
    let window = CGRect(x: -1200, y: 330, width: 400, height: 300)
    #expect(try script.steps[0].location(in: window) == CGPoint(x: -1160, y: 350))
    #expect(throws: Failure.self) { try script.steps[0].location(in: CGRect(x: 0, y: 0, width: 40, height: 20)) }
    for input in [
        #"[]"#,
        #"[{"action":"text","value":"no assertion"}]"#,
        #"[{"action":"expect","x":-1,"y":2,"value":"invalid"}]"#,
        #"[{"action":"expect","x":1,"y":2,"value":"ok"},{"action":"wait","milliseconds":999999}]"#
    ] {
        #expect(throws: Failure.self) { try DesktopScript(app: nil, data: Data(input.utf8)) }
    }
}

@Test func pointerCoordinatesAreRelativeToImage() {
    let size = CGSize(width: 720, height: 450)
    #expect(InputSurface.normalized(CGPoint(x: 360, y: 225), size: size) == CGPoint(x: 0.5, y: 0.5))
    #expect(InputSurface.normalized(CGPoint(x: -2, y: -1), size: size) == .zero)
    #expect(InputSurface.normalized(.zero, size: .zero) == nil)
    let edge = InputSurface.normalized(CGPoint(x: 720, y: 453), size: size)
    #expect((edge?.x ?? 1) < 1 && (edge?.y ?? 1) < 1)
}

@Test func draggingKeepsEntireWindowOnTestDisplay() {
    let bounds = CGRect(x: -1440, y: 0, width: 1440, height: 900)
    let box = CGRect(x: -900, y: 250, width: 430, height: 278)
    let from = CGPoint(x: -800, y: 265)
    for destination in [CGPoint(x: -3000, y: -800), CGPoint(x: 2000, y: 2400), CGPoint(x: -660, y: 166)] {
        let next = DesktopApp.dragOrigin(box: box, from: from, to: destination, bounds: bounds)
        #expect(bounds.contains(CGRect(origin: next, size: box.size)))
    }
}

@Test func parkingUsesAnActualOuterCornerOnStaggeredMonitors() throws {
    let size = CGSize(width: 1440, height: 900)
    let hosts: [CGDirectDisplayID: CGRect] = [
        1: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        2: CGRect(x: -1280, y: -550, width: 1280, height: 800),
        3: CGRect(x: 1920, y: 320, width: 1680, height: 1050),
        4: CGRect(x: 1920, y: -480, width: 1680, height: 800)
    ]
    let parking = try #require(DisplayParking(hosts: hosts, size: size))
    #expect(parking.destination == CGRect(x: 3600, y: -1380, width: 1440, height: 900))
    for host in hosts.values {
        let contact = parking.destination.intersection(host)
        #expect(contact.isNull || contact.size == .zero)
    }
    #expect(DisplayParking(hosts: [:], size: size) == nil)
    #expect(DisplayParking(hosts: hosts, size: .zero) == nil)
}

@Test func parkedDisplayRejectsSharedEdgesMissingOrRearrangedScreens() throws {
    let home = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let parking = try #require(DisplayParking(hosts: [1: home], size: CGSize(width: 1440, height: 900)))
    let parked = parking.destination
    #expect(parking.matches(2, layout: [1: home, 2: parked]))
    #expect(!parking.matches(1, layout: [1: parked, 2: home]))
    #expect(!parking.matches(2, layout: [1: home, 2: parked.offsetBy(dx: 0, dy: 1)]))
    #expect(!parking.matches(2, layout: [1: home.offsetBy(dx: 30, dy: 0), 2: parked]))
    #expect(!parking.matches(2, layout: [2: parked]))
    #expect(!parking.matches(2, layout: [1: home, 2: parked, 3: home.offsetBy(dx: 0, dy: -1080)]))
}
