import Foundation
import Darwin

struct CacheCommand {
    static let config = """
    COMPILATION_CACHE_ENABLE_CACHING = YES
    COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS = YES
    """
    let cache: BuildCache
    let projects: [String]
    let compiler: Bool
    let automatic: Bool
    let mapping: Bool

    init(cache: BuildCache = BuildCache(), settings: [String: Any] = UserDefaults.standard.persistentDomain(forName: "org.testrelay.desktop") ?? [:]) {
        self.cache = cache
        projects = settings["cacheProjects"] as? [String] ?? []
        compiler = settings["cacheCompiler"] as? Bool ?? true
        automatic = settings["cacheAutomatic"] as? Bool ?? false
        mapping = settings["cacheMapping"] as? Bool ?? false
    }

    func manage(_ args: [String]) throws -> Int32 {
        if args == ["clear"] {
            try cache.storage.clear()
            print("Cleared Mac Build Tools package snapshots.")
            return 0
        }
        if args == ["stats"] {
            let usage = try cache.storage.usage()
            print("Package snapshots: \(usage.snapshots) (\(usage.bytes) bytes)")
            if let last = usage.report { print("Compiler hits: \(last.hits), misses: \(last.misses), mapped: \(last.mapped)") }
            return 0
        }
        guard args.first == "prepare", let path = args.last,
              ["xcworkspace", "xcodeproj"].contains(URL(fileURLWithPath: path).pathExtension) else { throw Failure(usage) }
        let registered: [String]
        switch Array(args.dropFirst().dropLast()) {
        case []: registered = projects
        case ["--automatic"]:
            if !automatic { return 0 }
            registered = projects
        case let options where options.count == 2 && options.first == "--from":
            registered = [BuildCache.physical(URL(fileURLWithPath: options[1])).path]
        default: throw Failure(usage)
        }
        let count = try cache.prepareSelected(URL(fileURLWithPath: path), registered: registered)
        print(count == 0 ? "No matching packages to prepare." : "Prepared worktree packages.")
        return 0
    }

    // Only use paths belonging to a registered main checkout or a verified Git peer.
    // Xcode still computes compiler keys and builds the final product for this destination.
    func mappings(_ project: URL, main: URL, derived: URL) -> [String] {
        guard let version = cache.toolchain,
              let plist = try? PropertyListSerialization.propertyList(from: version, format: nil) as? [String: Any],
              let number = plist["CFBundleShortVersionString"] as? String,
              number.compare("27.3", options: .numeric) != .orderedAscending else { return [] }
        var root = project.deletingLastPathComponent()
        while root.path != "/", !FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) {
            root.deleteLastPathComponent()
        }
        guard root.path != "/", derived.path != "/", derived.path != root.path else { return [] }
        let pins = (try? Data(contentsOf: cache.lock(project))) ?? Data()
        let scope = cache.storage.entry(project: main, pins: pins, toolchain: version).lastPathComponent.prefix(24)
        var paths: [String: String] = [:]
        for (url, label) in [(derived, "dd"), (root, "wt")] {
            for path in [url.path, BuildCache.physical(url).path] {
                guard path.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                    (97...122).contains($0) || "/_-.".utf8.contains($0) }) else { return [] }
                paths[path] = "/^\(label)-\(scope)"
                if path.hasPrefix("/private/tmp/") || path.hasPrefix("/private/var/") {
                    paths[String(path.dropFirst(8))] = paths[path]
                }
            }
        }
        let list = paths.keys.sorted { ($0.count, $0) > ($1.count, $1) }
            .map { "\($0)=\(paths[$0]!)" }.joined(separator: " ")
        return ["SWIFT", "CLANG"].flatMap { language in
            ["\(language)_ENABLE_PREFIX_MAPPING=YES", "\(language)_ENABLE_PROJECT_PREFIX_MAPPING=NO",
             "\(language)_OTHER_PREFIX_MAPPINGS=\(list)"]
        }
    }

    func build(_ arguments: [String]) throws -> Int32 {
        var args = arguments
        var registered = projects
        if args.first == "--from" {
            guard args.count > 2 else { throw Failure(usage) }
            registered = [BuildCache.physical(URL(fileURLWithPath: args[1])).path]
            args.removeFirst(2)
        }
        let forceMapping = args.first == "--map-paths"
        if forceMapping { args.removeFirst() }
        guard !args.isEmpty else { throw Failure(usage) }
        func option(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i+1]
        }
        let enable = args.last(where: { $0.hasPrefix("COMPILATION_CACHE_ENABLE_CACHING=") })
            .map { $0.hasSuffix("=YES") } ?? compiler
        var extra: [String] = []
        if enable {
            if !args.contains(where: { $0.hasPrefix("COMPILATION_CACHE_ENABLE_CACHING=") }) {
                extra.append("COMPILATION_CACHE_ENABLE_CACHING=YES")
            }
            if !args.contains(where: { $0.hasPrefix("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=") }) {
                extra.append("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES")
            }
        }
        var mapped = false
        if let path = option("-workspace") ?? option("-project") {
            let project = BuildCache.physical(URL(fileURLWithPath: path))
            if !args.contains("-clonedSourcePackagesDirPath"), !args.contains("-derivedDataPath") {
                do { _ = try cache.prepareSelected(project, registered: registered) }
                catch { report("Package reuse skipped. \(error)") }
            }
            if enable, mapping || forceMapping, option("-configuration") == "Debug",
               !args.contains(where: { $0.contains("PREFIX_MAPPING") }),
               let main = registered.map({ URL(fileURLWithPath: $0) }).first(where: { candidate in
                   candidate.path == project.path ||
                   (try? cache.peers(candidate).contains { $0.path == project.path }) == true
               }) {
                let folder = option("-derivedDataPath").map { URL(fileURLWithPath: $0) } ?? cache.folder(project)
                let flags = mappings(project, main: main, derived: folder)
                extra += flags
                mapped = !flags.isEmpty
            }
        }
        if forceMapping && !mapped { report("Skipped path mapping. Check project registration, Debug configuration, paths and Xcode version.") }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
        child.arguments = args + extra
        return try run(child, track: enable && !args.contains("-quiet") && !args.contains("-json")
                       && !args.contains("COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=NO"), mapped: mapped)
    }

    func run(_ child: Process, track: Bool, mapped: Bool) throws -> Int32 {
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, { _ in })
            let listener = DispatchSource.makeSignalSource(signal: number, queue: .global())
            listener.setEventHandler { stop(child, signal: number) }
            listener.resume()
            return listener
        }
        defer { signals.forEach { $0.cancel() } }
        let output = Pipe()
        if track { child.standardOutput = output }
        try child.run()
        var hits = 0, misses = 0, complete = false
        if track {
            var buffer = Data()
            while true {
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                FileHandle.standardOutput.write(chunk)
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    switch String(decoding: buffer[..<end], as: UTF8.self) {
                    case "Cache hit": hits += 1
                    case "Cache miss": misses += 1
                    case "** BUILD SUCCEEDED **", "** TEST SUCCEEDED **", "** TEST BUILD SUCCEEDED **": complete = true
                    default: break
                    }
                    buffer.removeSubrange(...end)
                }
                if buffer.count > 65536 { buffer.removeAll() }
            }
        }
        child.waitUntilExit()
        let code = status(child)
        if code == 0 && complete {
            do { try cache.storage.record(.init(hits: hits, misses: misses, mapped: mapped)) }
            catch { report("Could not record compiler statistics. \(error)") }
        }
        return code
    }
}
