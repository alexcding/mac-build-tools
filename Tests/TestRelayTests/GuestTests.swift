import SwiftUI
import Testing
import Virtualization
@testable import testrelay

private func writeBase(_ root: URL) throws {
    let metadata = """
    {"version":1,"os":"darwin","arch":"arm64","cpuCountMin":2,"memorySizeMin":4294967296,
    "hardwareModel":"AQ==","ecid":"Ag==","shares":["/"],"network":"shared"}
    """
    try Data(metadata.utf8).write(to: root.appendingPathComponent("config.json"))
    for name in ["disk.img", "nvram.bin", "unrelated-file"] {
        try Data(repeating: 123, count: 65536).write(to: root.appendingPathComponent(name))
    }
}

@Test func guestRequestRequiresAnExplicitLocalBaseForDirectLaunch() throws {
    #expect(try GuestRequest([]).base == nil)
    let folder = try GuestRequest(["--base", "~/Documents/TestRelay/VMs/Test Mac"]).base
    #expect(folder?.path == NSHomeDirectory() + "/Documents/TestRelay/VMs/Test Mac")
    for flags in [["--base"], ["--base", "https://example.org/remote"], ["--app", "a"],
                  ["--base", "one", "--base", "two"], ["--base", "vm", "--extended"]] {
        #expect(throws: Failure.self) { try GuestRequest(flags) }
    }
}

@Test func guestLibraryListsOnlyCompleteLocalImagesAndRechecksAtLaunch() throws {
    try Workspace.withTemporaryRoot { fixture in
        let library = try GuestDisk.library(in: fixture.root)
        let files = FileManager.default
        func folder(_ name: String) throws -> URL {
            let url = library.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: url, withIntermediateDirectories: false)
            try writeBase(url)
            return url
        }
        let ready = try folder("Xcode 27.nosync")
        _ = try folder("Xcode 9")
        _ = try folder(".downloading")
        let suspended = try folder("Suspended")
        try Data([1]).write(to: suspended.appendingPathComponent("state.vzvmsave"))
        try files.createSymbolicLink(at: library.appendingPathComponent("Link"), withDestinationURL: ready)
        let partial = try folder("Incomplete")
        try files.removeItem(at: partial.appendingPathComponent("disk.img"))
        let invalid = try folder("Invalid")
        try Data("{}".utf8).write(to: invalid.appendingPathComponent("config.json"))
        let images = try GuestDisk.images(in: library)
        #expect(images.map(\.name) == ["Xcode 9", "Xcode 27"])
        let selected = try #require(images.last)
        #expect(selected.id.path == ready.path)
        #expect(selected.memory == 4 << 30)
        #expect(selected.diskBytes > 0)
        try Data([1]).write(to: ready.appendingPathComponent("overlay.asif"))
        #expect(throws: Failure.self) { try GuestDisk(base: selected.id) }
        #expect(try GuestDisk.images(in: library).map(\.name) == ["Xcode 9"])
    }
}

@Test func privateGuestCopiesDoNotShareWritesOrCopyHostFiles() throws {
    try Workspace.withTemporaryRoot { fixture in
        let base = fixture.root
        try writeBase(base)
        let first = try GuestDisk(base: base)
        defer { try? first.remove() }
        let second = try GuestDisk(base: base)
        defer { try? second.remove() }
        #expect(first.root != second.root)
        let contents = try FileManager.default.contentsOfDirectory(atPath: first.root.path)
        #expect(Set(contents) == ["disk.img", "nvram.bin"])
        #expect(SessionUsage.storage(in: first.root)?.privateBytes == 0)
        for name in contents {
            let copy = first.root.appendingPathComponent(name)
            try Data([9, 8, 7]).write(to: copy)
            let original = try Data(contentsOf: base.appendingPathComponent(name))
            #expect(original.count == 65536)
            #expect(try Data(contentsOf: second.root.appendingPathComponent(name)) == original)
        }
        try first.remove()
        #expect(!FileManager.default.fileExists(atPath: first.root.path))
        #expect(FileManager.default.fileExists(atPath: second.disk.path))
        #expect(FileManager.default.fileExists(atPath: base.appendingPathComponent("disk.img").path))
    }
}

@Test func guestMemoryDoesNotCountUnrelatedProcessesHoldingTheDisk() throws {
    try Workspace.withTemporaryRoot { fixture in
        try writeBase(fixture.root)
        let file = fixture.root.appendingPathComponent("disk.img")
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        #expect(SessionUsage.GuestProcess(disk: file) == nil)
    }
}

@Test func compressedLibraryRequiresOneRegularDiskWithoutMountingItDuringDiscovery() throws {
    try Workspace.withTemporaryRoot { fixture in
        let files = FileManager.default
        let base = fixture.root.appendingPathComponent("Test.nosync", isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: false)
        try writeBase(base)
        let raw = base.appendingPathComponent("disk.img")
        let archive = base.appendingPathComponent("disk.dmg")
        try Data([1]).write(to: archive)
        #expect(try GuestDisk.images(in: fixture.root).isEmpty)
        #expect(throws: Failure.self) { try GuestDisk(base: base) }
        try files.removeItem(at: raw)
        let image = try #require(try GuestDisk.images(in: fixture.root).first)
        #expect(image.compressed)
        #expect(image.name == "Test")
        #expect(throws: Failure.self) { try GuestDisk(base: base) }
        try files.removeItem(at: archive)
        try files.createSymbolicLink(at: archive, withDestinationURL: base.appendingPathComponent("unrelated-file"))
        #expect(try GuestDisk.images(in: fixture.root).isEmpty)
        #expect(throws: Failure.self) { try GuestDisk(base: base) }
    }
}

@Test func libraryRequiresAnIntactReadOnlyRuntimeLayer() throws {
    try Workspace.withTemporaryRoot { fixture in
        let files = FileManager.default
        let folder = fixture.root.appendingPathComponent("iOS.nosync", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try writeBase(folder)
        let disk = folder.appendingPathComponent("disk.dmg")
        try files.moveItem(at: folder.appendingPathComponent("disk.img"), to: disk)
        let receipt = folder.appendingPathComponent("local-checksums.json")
        let layer = folder.appendingPathComponent("runtime.asif")
        try Data(#"{"files":{"runtime.asif":"sha256:abc"},"runtime":{"version":1,"platform":"iOS"}}"#.utf8).write(to: receipt)
        #expect(try GuestDisk.images(in: fixture.root).isEmpty)
        #expect(throws: Failure.self) { try GuestDisk(base: folder) }
        try files.createSymbolicLink(at: layer, withDestinationURL: disk)
        #expect(try GuestDisk.images(in: fixture.root).isEmpty)
        try files.removeItem(at: layer)
        try Data("shdw".utf8).write(to: layer)
        #expect(try GuestDisk.images(in: fixture.root).isEmpty)
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: layer.path)
        let ready = try #require(GuestDisk.images(in: fixture.root).first)
        #expect(ready.runtimeBytes > 0 && ready.memory == 8 << 30)
        try files.removeItem(at: receipt)
        #expect(try GuestDisk.images(in: fixture.root).isEmpty)
    }
}

#if canImport(DiskImageKit) && arch(arm64)
@Test func compressedSessionsHaveSeparateOverlaysAndReleaseTheirMounts() throws {
    guard #available(macOS 27, *) else { return }
    try Workspace.withTemporaryRoot { fixture in
        func create(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            process.arguments = ["image", "create"] + args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        let files = FileManager.default
        let base = fixture.root
        try writeBase(base)
        try files.removeItem(at: base.appendingPathComponent("disk.img"))
        let src = base.appendingPathComponent("source", isDirectory: true)
        try files.createDirectory(at: src, withIntermediateDirectories: false)
        try create(["blank", "--format", "ASIF", "--fs", "None", "--size", "70M",
                    src.appendingPathComponent("disk.img").path])
        let archive = base.appendingPathComponent("disk.dmg")
        try create(["from", "--format", "ULFO", "--volumeName", "TestRelayTest", src.path, archive.path])
        let original = try Data(contentsOf: archive)
        let first = try GuestDisk(base: base)
        defer { try? first.remove() }
        let second = try GuestDisk(base: base)
        defer { try? second.remove() }
        #expect(first.readOnlyBase != second.readOnlyBase)
        #expect(first.compressed && second.compressed)
        #expect(throws: (any Error).self) { try FileHandle(forWritingTo: first.readOnlyBase) }
        #expect(SessionUsage.storage(in: first.root)?.privateBytes == 0)
        for _ in 0..<2 {
            // Both creation and the resume path must open the same private layer.
            try autoreleasepool { _ = try IsolatedMac.storage(for: first) }
        }
        #expect(files.fileExists(atPath: first.disk.path))
        #expect(!files.fileExists(atPath: second.disk.path))
        #expect((SessionUsage.storage(in: first.root)?.privateBytes ?? 0) > 0)
        let frozen = base.appendingPathComponent("runtime.asif")
        try files.copyItem(at: first.disk, to: frozen)
        try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: frozen.path)
        let receipt = base.appendingPathComponent("local-checksums.json")
        try Data(#"{"files":{"runtime.asif":"sha256:abc"},"runtime":{"version":1,"platform":"iOS"}}"#.utf8).write(to: receipt)
        let imported = try GuestDisk(base: base)
        defer { try? imported.remove() }
        #expect(imported.hasRuntime)
        #expect(files.contentsEqual(atPath: frozen.path, andPath: imported.disk.path))
        try autoreleasepool { _ = try IsolatedMac.storage(for: imported) }
        let previous = try Data(contentsOf: frozen)
        try Data("only this session".utf8).write(to: imported.disk)
        #expect(try Data(contentsOf: frozen) == previous)
        try imported.remove()
        try first.remove()
        #expect(!files.fileExists(atPath: first.root.path))
        #expect(files.fileExists(atPath: second.readOnlyBase.path))
        try second.remove()
        #expect(!files.fileExists(atPath: second.root.path))
        #expect(try Data(contentsOf: archive) == original)
    }
}
#endif

@Test func suspendedGuestKeepsItsMenuIdentityAndPrivateStateUntilDiscarded() throws {
    try Workspace.withTemporaryRoot { fixture in
        try writeBase(fixture.root)
        let disk = try GuestDisk(base: fixture.root)
        defer { try? disk.remove() }
        let directory = fixture.root.appendingPathComponent("items")
        var job = Activity(kind: .guest, hasViewer: true, project: "Test")
        let card = try #require(job.publish(in: directory))
        #expect(Activity.current(in: directory) == [job])
        try Data("saved state".utf8).write(to: disk.savedState)
        job.suspended = true
        #expect(job.publish(in: directory) == card)
        #expect(Activity.current(in: directory) == [job])
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("state.vzvmsave").path))
        job.suspended = nil
        #expect(job.publish(in: directory) == card)
        #expect(Activity.current(in: directory) == [job])
        try disk.remove()
        #expect(!FileManager.default.fileExists(atPath: disk.savedState.path))
        #expect(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("disk.img").path))
    }
}

@Test func isolatedGuestRefusesIncompleteSuspendedAndLinkedBases() throws {
    try Workspace.withTemporaryRoot { fixture in
        let base = fixture.root
        #expect(throws: Failure.self) { try GuestDisk(base: base) }
        try writeBase(base)
        for name in ["overlay.asif", "state.vzvmsave"] {
            let file = base.appendingPathComponent(name)
            try Data().write(to: file)
            #expect(throws: Failure.self) { try GuestDisk(base: base) }
            try FileManager.default.removeItem(at: file)
        }
        for name in ["nvram.bin", "disk.img", "config.json"] {
            let file = base.appendingPathComponent(name)
            let original = file.appendingPathExtension("original")
            try FileManager.default.moveItem(at: file, to: original)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: original)
            #expect(throws: Failure.self) { try GuestDisk(base: base) }
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: original, to: file)
        }
        let metadata = base.appendingPathComponent("config.json")
        let linux = try String(contentsOf: metadata, encoding: .utf8).replacingOccurrences(of: "darwin", with: "linux")
        try Data(linux.utf8).write(to: metadata)
        #expect(throws: Failure.self) { try GuestDisk(base: base) }
    }
}

@Test @MainActor func isolatedViewerWaitsForAnExplicitGuest() async throws {
    _ = NSApplication.shared
    let guest = IsolatedMac()
    let desktop = VirtualDesktop(guest: guest)
    let view = NSHostingView(rootView: IsolatedMacView(desktop: desktop, guest: guest))
    view.frame = CGRect(x: 0, y: 0, width: 800, height: 540)
    view.layoutSubtreeIfNeeded()
    #expect(!guest.busy)
    #expect(guest.machine == nil)
    #expect(guest.activity == nil)
    #expect(guest.disk == nil)
    await guest.suspend()
    await guest.resume()
    #expect(!guest.suspended)
    #expect(!guest.transferring)
    #expect(!guest.busy)
    desktop.startEmbedded()
    #expect(desktop.files == nil)
    #expect(desktop.frame == nil)
    await guest.stop()
    #expect(guest.machine == nil)
}

@Test @MainActor func onlyOneVMRunsAtATime() throws {
    try Workspace.withTemporaryRoot { fixture in
        var first = IsolatedMac.takeSlot(in: fixture.root)
        #expect(first != nil)
        #expect(IsolatedMac.takeSlot(in: fixture.root) == nil)
        first = nil
        #expect(IsolatedMac.takeSlot(in: fixture.root) != nil)
    }
}

@Test @MainActor func newGuestLibraryIsPrivateAndSupportsNewFolders() throws {
    _ = NSApplication.shared
    try Workspace.withTemporaryRoot { fixture in
        let documents = fixture.root.appendingPathComponent("Documents", isDirectory: true)
        let library = try GuestDisk.library(in: documents)
        let files = FileManager.default
        #expect(library.path == fixture.root.path + "/Documents/TestRelay/VMs")
        let attributes = try files.attributesOfItem(atPath: library.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        #expect(try files.contentsOfDirectory(atPath: library.path).isEmpty)
        #expect(throws: Failure.self) { try GuestDisk(base: library) }

        let picker = IsolatedMacView.folderPicker(in: library)
        #expect(picker.directoryURL?.resolvingSymlinksInPath().path == library.resolvingSymlinksInPath().path)
        #expect(picker.canCreateDirectories)
        #expect(picker.canChooseDirectories)
        #expect(!picker.canChooseFiles)

        let existing = library.appendingPathComponent("Test Mac")
        try files.createDirectory(at: existing, withIntermediateDirectories: false)
        #expect(try GuestDisk.library(in: documents) == library)
        #expect(files.fileExists(atPath: existing.path))
    }
}

@Test func documentsRemainsDefaultWithAnExistingTartLibrary() throws {
    try Workspace.withTemporaryRoot { fixture in
        let tart = fixture.root.appendingPathComponent(".tart/vms", isDirectory: true)
        try FileManager.default.createDirectory(at: tart, withIntermediateDirectories: true)
        let documents = fixture.root.appendingPathComponent("Documents", isDirectory: true)
        let library = try GuestDisk.library(in: documents)
        #expect(library.path == documents.path + "/TestRelay/VMs")
        #expect(try FileManager.default.contentsOfDirectory(atPath: tart.path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("Library").path))
    }
}
