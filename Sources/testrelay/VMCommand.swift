import Darwin
import Foundation

/// Replace the CLI so cancellation and exit codes reach the VM supervisor.
/// Never look for a helper in the caller's worktree.
func launchVMCommand(_ arguments: [String]) throws -> Never {
    let exe = toolURL.resolvingSymlinksInPath()
    let resources = exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
    let script = resources.appendingPathComponent("Scripts/vm_cli.py")
    guard FileManager.default.isReadableFile(atPath: script.path) else {
        throw Failure("Use the packaged Mac Build Tools.app or run Scripts/vm_cli.py from the checkout.")
    }
    let python = "/usr/bin/python3"
    let argv = ([python, "-I", "-B", script.path] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    guard argv.dropLast().allSatisfy({ $0 != nil }) else { throw Failure("Could not prepare the VM command.") }
    _ = argv.withUnsafeBufferPointer { execv(python, $0.baseAddress!) }
    throw Failure("Could not start the VM helper. Install the Xcode command line tools.")
}
