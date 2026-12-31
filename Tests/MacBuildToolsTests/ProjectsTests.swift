import Foundation
import Testing
@testable import MacBuildTools

@Test func anAppRunSaysWhatHappened() throws {
    func run(_ fields: String) throws -> TestRun {
        try JSONDecoder().decode(TestRun.self, from: Data(#"{"id":"A","kind":"app","pid":1,"project":"P","scheme":"S","path":"/p","branch":"b","phase":"Finished","started":0,"ended":1,"tests":[],\#(fields)}"#.utf8))
    }
    #expect(try run(#""code":65"#).summary(alive: false) == "Couldn’t open")
    #expect(try run(#""code":1,"opened":true"#).summary(alive: false) == "Quit with an error")
    #expect(try run(#""code":0,"opened":true"#).summary(alive: false) == "Closed")
    #expect(try run(#""code":130,"stopped":true"#).summary(alive: false) == "Closed")
}

@Test func aFailureSaysWhereItWas() {
    func told(_ text: String?) -> [String] { let told = TestRun.Test(name: "A/b", state: "failed", message: text).told; return [told.message, told.place] }
    #expect(told("a (b) failed (SearchTests.swift:42)") == ["a (b) failed", "SearchTests.swift, line 42"])
    #expect(told("Expectation failed: (x) (NoteTests.swift:7:3)") == ["Expectation failed: (x)", "NoteTests.swift, line 7"])
    #expect(told("It broke (really)") == ["It broke (really)", ""] && told(nil) == ["", ""])
}

@Test @MainActor func aProjectIsOneRowWithItsNewestRun() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), runs = root.appendingPathComponent("Runs"), peers = root.appendingPathComponent("Runners")
    defer { try? FileManager.default.removeItem(at: root) }
    for folder in [runs, peers] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data("{\"pin\":\"abc\"}".utf8).write(to: peers.appendingPathComponent("mini.json"))
    try Data(#"{"on":true,"host":"mini","tests":true,"apps":false,"projects":{"a":{"name":"Orbit","path":"/o"},"b":{"name":"Cascade","path":"/c","tests":false}}}"#.utf8)
        .write(to: root.appendingPathComponent("agents.json"))
    func run(_ id: String, _ started: Double, _ code: Int, sender: String = "null") throws {
        try Data(#"{"id":"\#(id)","pid":1,"project":"P","scheme":"S","path":"\#(root.path)/P","root":"\#(root.path)","branch":"b","host":"mini","phase":"Finished","started":\#(started),"ended":\#(started + 1),"code":\#(code),"repository":"a","device":"iPhone 17","plan":"","sender":\#(sender),"tests":[]}"#.utf8)
            .write(to: runs.appendingPathComponent(id + ".json"))
    }
    try run("OLD", 10, 0)
    try run("NEW", 20, 1)
    // Another Mac's run here is not this Mac's project.
    try run("SENT", 30, 0, sender: #"{"id":"x","name":"Air"}"#)
    let macs = PairedMacs(directory: peers), store = RunStore(directory: runs)
    await store.load()
    let list = SentProject.list(macs, store)
    #expect(list.map(\.name) == ["Cascade", "Orbit"] && list.map { $0.run?.id } == [nil, "NEW"] && list.map(\.tests) == [false, true])
    #expect(list.map { $0.line() } == ["Nothing run yet", "Tests couldn’t finish"])
    #expect(macs.on && macs.kinds == "Tests" && macs.explanation.contains("runs tests, it happens on mini"))
    let last = try #require(list[1].run)
    #expect(last.again == nil)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("P"), withIntermediateDirectories: true)
    #expect(last.again == ["test", "--host", "mini", "--project", "P", "--scheme", "S", "--ios", "iPhone 17"])
}
