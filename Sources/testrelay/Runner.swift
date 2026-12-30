import Darwin
import Foundation
import os

func report(_ message: String) {
    FileHandle.standardError.write(Data("testrelay: \(message)\n".utf8))
}

let toolURL = Bundle.main.executableURL!

// Foundation launches Process in its own process group on macOS. Never signal
// a group unless we have checked that the process became its leader.
func stop(_ child: Process, signal number: Int32 = SIGTERM) {
    guard child.isRunning else { return }
    let pid = child.processIdentifier
    if pid > 1 { kill(getpgid(pid) == pid ? -pid : pid, number) }
}

// A command can exit with background children still holding its output pipe.
// Reap its remaining group on exit, independently of the console's EOF reader.
// Record group ownership at launch, never infer it from a stale process ID.
func launchCommand(_ command: Process) throws {
    let ownsGroup = OSAllocatedUnfairLock(initialState: false)
    command.terminationHandler = { child in
        let pid = child.processIdentifier
        guard ownsGroup.withLock({ $0 }), getpgid(pid) == -1, errno == ESRCH else { return }
        kill(-pid, SIGKILL)
    }
    try ownsGroup.withLock { owned in
        try command.run()
        let pid = command.processIdentifier
        owned = pid > 1 && getpgid(pid) == pid
    }
}

func terminateGroup(_ process: Process) {
    guard process.isRunning, process.processIdentifier > 1 else { return }
    stop(process)
    for _ in 0..<15 where process.isRunning { usleep(10_000) }
    if process.isRunning { stop(process, signal: SIGKILL); process.waitUntilExit() }
}

func status(_ child: Process) -> Int32 {
    child.terminationReason == .exit ? child.terminationStatus : 128 + child.terminationStatus
}

func filterWrites(_ child: Process, in workspace: Workspace, args: [String]) {
    // This limits direct filesystem writes. Services contacted over IPC
    // still have their own permissions. Never treat it as a security boundary.
    let profile = #"""
    (version 1)
    (allow default)
    (deny file-write*)
    (allow file-write* (subpath (param "ROOT"))
        (literal "/dev/null") (literal "/dev/tty") (regex #"^/dev/ttys[0-9]+$"))
    """#
    child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    child.arguments = ["-D", "ROOT=" + workspace.root.path, "-p", profile, "/usr/bin/env", "--"] + args
}

func localRun(_ args: [String], workspaceOnly: Bool = false, extra: [String] = [], demo: Bool = false) throws -> Int32 {
    try Workspace.withTemporaryRoot { workspace in
        let child = Process()
        let preparation = workspace.preparation
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, { _ in })
            let listener = DispatchSource.makeSignalSource(signal: number, queue: .global())
            listener.setEventHandler {
                preparation.cancel()
                stop(child, signal: number)
            }
            listener.resume()
            return listener
        }
        defer { signals.forEach { $0.cancel() } }
        if demo {
            try FileManager.default.createDirectory(at: workspace.project, withIntermediateDirectories: false)
        } else {
            try workspace.snapshot()
        }
        try workspace.configure(child, profile: workspaceOnly ? nil : DeveloperEnvironment(), extra: extra)
        child.environment?["TESTRELAY_FRAME"] = workspace.root.appendingPathComponent("frame.png").path
        filterWrites(child, in: workspace, args: args)
        if workspaceOnly {
            report("Workspace only. Writes outside the clone can persist.")
            child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            child.arguments = ["--"] + args
        }
        guard !preparation.isCancelled else { throw Failure("Interrupted before launch.") }
        try child.run()
        let activity = Activity(kind: demo ? .offscreen : .command, workspace: workspace.project,
                                childPID: child.processIdentifier, project: demo ? "Input demo" : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).lastPathComponent)
        let card = activity.publish()
        defer { if let card { try? FileManager.default.removeItem(at: card) } }
        child.waitUntilExit()
        return status(child)
    }
}

func archive(_ dir: URL, to file: URL) throws {
    try tar(["-cf", file.path, "-C", dir.path, "."])
}

func unpack(_ file: URL, to dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    try tar(["-xf", file.path, "--no-same-owner", "-C", dir.path])
}

private func tar(_ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    p.arguments = args
    p.environment = ["PATH": "/usr/bin:/bin", "COPYFILE_DISABLE": "1", "LC_ALL": "en_US.UTF-8"]
    p.standardInput = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    guard status(p) == 0 else { throw Failure("Workspace transfer failed (tar \(status(p))).") }
}
