import Foundation

struct Options {
    private var remaining: [String]
    init(_ arguments: [String]) { remaining = arguments }

    mutating func take(_ key: String) throws -> String? {
        guard let index = remaining.firstIndex(of: key) else { return nil }
        guard index + 1 < remaining.count else { throw Failure("Missing value for \(key)") }
        let value = remaining[index + 1]
        guard !value.isEmpty, !value.hasPrefix("-") else { throw Failure("Invalid value for \(key)") }
        remaining.removeSubrange(index...index + 1)
        return value
    }

    mutating func require(_ key: String) throws -> String {
        guard let value = try take(key) else { throw Failure("Expected \(key). See testrelay --help.") }
        return value
    }

    func finish() throws {
        guard remaining.isEmpty else { throw Failure("Unexpected arguments: \(remaining.joined(separator: " "))") }
    }
}

// A guest launch accepts only a local directory. It never interprets a
// reference as a registry download or falls back to a host device.
struct GuestRequest {
    let base: URL?

    init(_ args: [String]) throws {
        var options = Options(args)
        if let path = try options.take("--base") {
            guard !path.contains("://") else { throw Failure("Choose a local VM folder.") }
            base = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        } else {
            base = nil
        }
        try options.finish()
    }
}

// Adding even a corner-only screen can move the host Dock. Require the
// monitor option for every path that uses WindowServer display capture.
enum BackgroundRequest: Equatable {
    case preview, virtualDisplay, check, script(String)

    init(_ args: [String]) throws {
        guard !args.isEmpty else { self = .preview; return }
        guard args.first == "--virtual-display" else {
            throw Failure("For background window tests, add --virtual-display after --background. This adds a monitor and can move the Dock.")
        }
        switch Array(args.dropFirst()) {
        case []: self = .virtualDisplay
        case ["--check"]: self = .check
        default:
            var options = Options(Array(args.dropFirst()))
            self = .script(try options.require("--script"))
            try options.finish()
        }
    }
}

struct TestRequest {
    let job: Job
    let user: String
    let results: URL

    init(_ args: [String]) throws {
        var options = Options(args)
        user = try options.take("--user") ?? NSUserName()
        let scheme = try options.require("--scheme")
        let project = try options.require("--project")
        let plan = try options.take("--plan")
        let phone = try options.take("--ios")
        let output = try options.take("--result")
        try options.finish()

        let path = project as NSString
        guard !path.isAbsolutePath, !path.pathComponents.contains(".."),
              ["xcodeproj", "xcworkspace"].contains(path.pathExtension) else {
            throw Failure("Choose a relative .xcodeproj or .xcworkspace inside the current folder.")
        }
        var command = ["/usr/bin/xcodebuild", path.pathExtension == "xcodeproj" ? "-project" : "-workspace",
                       project, "-scheme", scheme]
        if let plan { command += ["-testPlan", plan] }
        if let phone {
            guard !phone.contains(","), !phone.contains("=") else { throw Failure("Give a simulator model name.") }
            // Delegate simulator selection and parallel clones to Xcode in
            // the testing account. No device IDs from the primary account.
            command += ["-destination", "platform=iOS Simulator,name=\(phone)",
                        "-parallel-testing-enabled", "YES", "-parallel-testing-worker-count", "2"]
        } else {
            command += ["-destination", "platform=macOS", "-parallel-testing-enabled", "NO"]
        }
        if let output {
            results = URL(fileURLWithPath: output)
            guard results.pathExtension == "xcresult" else { throw Failure("Use a .xcresult destination.") }
        } else {
            results = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Developer/TestRelay/Results")
                .appendingPathComponent("\(UUID().uuidString).xcresult")
        }
        job = Job(arguments: command, collectResults: true)
    }

    func execute(handshakeTimeout: Int? = nil) throws -> Int32 {
        let files = FileManager.default
        guard files.fileExists(atPath: job.arguments[2]) else { throw Failure("Project does not exist: \(job.arguments[2])") }
        guard !files.fileExists(atPath: results.path) else { throw Failure("Refusing to overwrite \(results.path)") }
        let peer = try connectWorker(user, timeout: handshakeTimeout)
        // Compilation can be silent for minutes after a responsive handshake.
        if handshakeTimeout != nil { peer.limitWait(seconds: 0) }
        try files.createDirectory(at: results.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try submit(job, to: peer, user: user, results: results)
    }
}

struct InputCheck {
    let request: TestRequest
    let platform: String

    static func confirmed(_ data: Data) -> Bool {
        guard let summary = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return summary["passedTests"] as? Int == 1 && summary["failedTests"] as? Int == 0
    }

    init(_ args: [String]) throws {
        var options = Options(args)
        let user = try options.take("--user") ?? NSUserName()
        let output = try options.take("--result")
        let phone = try options.take("--ios")
        try options.finish()
        platform = phone == nil ? "macOS" : "iOS Simulator"
        var flags = ["--project", "DesktopProbe.xcodeproj", "--scheme",
                     phone == nil ? "DesktopProbe" : "MobileProbe", "--user", user]
        if let phone { flags += ["--ios", phone] }
        if let output { flags += ["--result", output] }
        request = try TestRequest(flags)
    }
}

func verifyInput(_ args: [String]) throws -> Int32 {
    // Resolve relative output paths before entering the bundled sample.
    let checkInput = try InputCheck(args)
    let request = checkInput.request
    let repo = toolURL.resolvingSymlinksInPath()
    let packaged = repo.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Probe")
    let files = FileManager.default
    if !files.changeCurrentDirectoryPath(packaged.path) && !files.changeCurrentDirectoryPath("Examples/Probe") {
        throw Failure("Use the packaged application or run verify from the TestRelay checkout.")
    }
    let code = try request.execute(handshakeTimeout: 4)
    guard code == 0 else { return code }
    // A successful xcodebuild alone can mean that zero tests were selected.
    let check = Process()
    let output = Pipe()
    check.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    check.arguments = ["xcresulttool", "get", "test-results", "summary", "--path", request.results.path]
    check.standardOutput = output
    try check.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    check.waitUntilExit()
    guard status(check) == 0, InputCheck.confirmed(data) else {
        throw Failure("Could not confirm the background input test passed. Check the result bundle.")
    }
    print("Verified input and confirmation on \(checkInput.platform). One test passed.")
    return 0
}
