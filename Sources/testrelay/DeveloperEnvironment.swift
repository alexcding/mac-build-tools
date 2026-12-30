import Darwin
import Foundation

/// A disposable developer profile for local, write-filtered commands.
/// Installed runtimes and tools with external dependencies remain shared.
struct DeveloperEnvironment {
    let source: URL
    private let files = FileManager.default
    private let bins = [".local/bin", ".cargo/bin", ".bun/bin", "bin"]
    private let systemPaths = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin",
                               "/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    init(source: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.source = source.resolvingSymlinksInPath()
    }

    func prepare(home: URL, extra: [String], environment env: inout [String: String]) throws {
        var replacements: [String: String] = [:]
        var defaults: [String] = []
        for name in bins {
            let from = source.appendingPathComponent(name)
            let to = home.appendingPathComponent(name)
            try files.createDirectory(at: to, withIntermediateDirectories: true)
            replacements[from.path] = to.path
            defaults.append(to.path)
            guard files.fileExists(atPath: from.path) else { continue }
            for file in try files.contentsOfDirectory(at: from, includingPropertiesForKeys: nil) {
                let dest = to.appendingPathComponent(file.lastPathComponent)
                let type = try files.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
                if type == .typeSymbolicLink {
                    // rustup and bun dispatch by executable name. Keep their aliases
                    // local, but resolve external shims beside their dependencies.
                    let target = file.resolvingSymlinksInPath()
                    guard files.isExecutableFile(atPath: target.path) else { continue }
                    let local = target.deletingLastPathComponent().path == from.resolvingSymlinksInPath().path
                    try files.createSymbolicLink(atPath: dest.path, withDestinationPath: local ? target.lastPathComponent : target.path)
                } else if type == .typeRegular && files.isExecutableFile(atPath: file.path) {
                    try clone(file, dest)
                }
            }
        }
        let rust = home.appendingPathComponent(".rustup")
        try files.createDirectory(at: rust, withIntermediateDirectories: true)
        let installed = env["RUSTUP_HOME"].map { URL(fileURLWithPath: $0) } ?? source.appendingPathComponent(".rustup")
        let settings = installed.appendingPathComponent("settings.toml")
        if files.fileExists(atPath: settings.path) {
            try clone(settings.resolvingSymlinksInPath(), rust.appendingPathComponent("settings.toml"))
        }
        let tools = installed.appendingPathComponent("toolchains")
        if files.fileExists(atPath: tools.path) {
            try files.createSymbolicLink(at: rust.appendingPathComponent("toolchains"), withDestinationURL: tools)
        }

        let apps = home.appendingPathComponent("Applications")
        try files.createDirectory(at: apps, withIntermediateDirectories: false)
        let originals = source.appendingPathComponent("Applications")
        if files.fileExists(atPath: originals.path) {
            for app in try files.contentsOfDirectory(at: originals, includingPropertiesForKeys: nil)
                where app.pathExtension == "app" {
                try clone(app, apps.appendingPathComponent(app.lastPathComponent))
            }
        }
        for name in extra {
            let item = source.appendingPathComponent(name)
            let target = home.appendingPathComponent(name)
            guard !name.isEmpty, !name.hasPrefix("/"),
                  !name.components(separatedBy: "/").contains(where: { ["", ".", ".."].contains($0) }),
                  item.resolvingSymlinksInPath().path.hasPrefix(source.path + "/"),
                  !files.fileExists(atPath: target.path) else {
                throw Failure("Choose a non-overlapping path inside your home directory: \(name)")
            }
            var parent = home
            for component in name.components(separatedBy: "/").dropLast() {
                parent.appendPathComponent(component)
                if mkdir(parent.path, 0o700) != 0 {
                    guard errno == EEXIST,
                          try files.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType == .typeDirectory else {
                        throw Failure("Invalid profile destination: \(name)")
                    }
                }
            }
            try clone(item.resolvingSymlinksInPath(), target)
        }

        let paths = (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        var seen = Set<String>()
        let search = paths.map { path in
            replacements[path] ?? replacements[URL(fileURLWithPath: path).resolvingSymlinksInPath().path] ?? path
        }
        var resolved = (search + defaults + systemPaths).filter { seen.insert($0).inserted }
        // The /usr/bin Swift shim tries to write xcrun_db outside TMPDIR.
        // Use the selected toolchain directly, respecting earlier PATH overrides.
        if env["TOOLCHAINS"] == nil, let index = resolved.firstIndex(of: "/usr/bin"),
           let tools = swiftTools(env), !resolved.contains(tools) {
            resolved.insert(tools, at: index)
        }
        env["PATH"] = resolved.joined(separator: ":")
        for (variable, relative) in [
            "CARGO_HOME": ".cargo", "RUSTUP_HOME": ".rustup", "BUN_INSTALL": ".bun",
            "XDG_CONFIG_HOME": ".config", "XDG_DATA_HOME": ".local/share", "XDG_STATE_HOME": ".local/state",
            "npm_config_prefix": ".local", "npm_config_cache": ".cache/npm", "PIP_CACHE_DIR": ".cache/pip",
            "UV_CACHE_DIR": ".cache/uv", "GOPATH": "go", "PYTHONUSERBASE": ".local",
            "CFFIXED_USER_HOME": "", "ZDOTDIR": "", "GRADLE_USER_HOME": ".gradle"
        ] {
            env[variable] = home.appendingPathComponent(relative).path
        }
        env["TESTRELAY_APPLICATIONS"] = "\(apps.path):/Applications:/System/Applications"
    }

    private func swiftTools(_ env: [String: String]) -> String? {
        let selection = Process()
        selection.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        selection.arguments = ["--print-path"]
        selection.environment = env
        let pipe = Pipe()
        selection.standardOutput = pipe
        selection.standardError = FileHandle.nullDevice
        do { try selection.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        selection.waitUntilExit()
        guard status(selection) == 0 else { return nil }
        let developer = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let bin = developer + "/Toolchains/XcodeDefault.xctoolchain/usr/bin"
        return files.isExecutableFile(atPath: bin + "/swift") ? bin : nil
    }

    private func clone(_ file: URL, _ destination: URL) throws {
        let type = try files.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
        switch type {
        case .typeDirectory:
            try files.createDirectory(at: destination, withIntermediateDirectories: false)
            for entry in try files.contentsOfDirectory(at: file, includingPropertiesForKeys: nil) {
                try clone(entry, destination.appendingPathComponent(entry.lastPathComponent))
            }
        case .typeRegular, .typeSymbolicLink:
            guard clonefile(file.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
                throw Failure("Cannot clone \(file.path): \(String(cString: strerror(errno)))")
            }
        default: throw Failure("Unsupported file type at \(file.path)")
        }
    }
}
