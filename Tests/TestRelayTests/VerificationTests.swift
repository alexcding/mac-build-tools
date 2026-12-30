import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import testrelay

@Test func bundledChecks() throws {
    let desktop = try InputCheck(["--user", "worker1", "--result", "Probe.xcresult"])
    #expect(desktop.request.user == "worker1")
    #expect(desktop.request.job.arguments.contains("DesktopProbe"))
    #expect(desktop.request.job.arguments.contains("platform=macOS"))
    #expect(desktop.request.results.path == FileManager.default.currentDirectoryPath + "/Probe.xcresult")
    let mobile = try InputCheck(["--ios", "iPhone 18 Pro"])
    #expect(mobile.request.job.arguments.contains("MobileProbe"))
    #expect(mobile.request.job.arguments.contains("platform=iOS Simulator,name=iPhone 18 Pro"))
    #expect(throws: Failure.self) { try InputCheck(["--ios", "iPhone,platform=macOS"]) }
    #expect(throws: Failure.self) { try InputCheck(["--project", "Other.xcodeproj"]) }
}

@Test func previewCheckFailsClosed() throws {
    #expect(throws: Failure.self) { try verifyPreview(NSUserName()) }
    #expect(throws: Failure.self) { try validateFrame(.unavailable("disabled")) }
    #expect(throws: Failure.self) { try validateFrame(.image(Data([0,1,2]))) }
    #expect(throws: Failure.self) { try validateFrame(.files([])) }
}

@Test func previewCheckRefusesDisabledWorker() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
    let client = try Channel(descriptors[0])
    let worker = try Channel(descriptors[1])
    client.limitWait(seconds: 1)
    worker.limitWait(seconds: 1)
    try client.send(.checkPreview, JSONEncoder().encode(UUID()))
    do {
        try handleJob(worker, previews: false, permitted: { true })
        Issue.record("Capture should be refused when previews are disabled.")
    } catch let error as Failure {
        #expect(error.description.contains("Enable desktop previews"))
    }
    let (kind, flags) = try client.receive()
    #expect(kind == .ready && flags == Data([0]))
}

@Test func busyWorkerTimesOut() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
    defer { close(descriptors[1]) }
    let client = try Channel(descriptors[0])
    client.limitWait(seconds: 1)
    do {
        _ = try client.receive()
        Issue.record("Busy connection should not succeed.")
    } catch let error as Failure {
        #expect(error.description.contains("busy"))
    }
}

@Test func verifiedFrameRoundTrip() throws {
    let canvas = try #require(CGContext(data: nil, width: 240, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    canvas.setFillColor(red: 0.2, green: 0.45, blue: 0.9, alpha: 1)
    canvas.fill(CGRect(x: 10, y: 10, width: 140, height: 100))
    let jpeg = try PreviewServer.encode(#require(canvas.makeImage()))
    let size = try validateFrame(.image(jpeg))
    #expect(size.width == 240 && size.height == 180)
}

@Test func emptyOrFailedInputTestCannotPass() {
    #expect(InputCheck.confirmed(Data(#"{"passedTests":1,"failedTests":0}"#.utf8)))
    #expect(!InputCheck.confirmed(Data(#"{"passedTests":0,"failedTests":0}"#.utf8)))
    #expect(!InputCheck.confirmed(Data(#"{"passedTests":1,"failedTests":1}"#.utf8)))
    #expect(!InputCheck.confirmed(Data()))
}
