import Foundation

// One server per trusted project. The client supplies argv, never a new cwd.
enum MCP {
    typealias Object = [String: Any]

    private static func tool(_ name: String, _ description: String, required: [String],
                             strings: [String] = [], command: Bool = false) -> Object {
        var fields: Object = [:]
        for key in strings { fields[key] = ["type": "string"] }
        if command { fields["argv"] = ["type": "array", "minItems": 1, "items": ["type": "string"]] }
        return ["name": name, "description": description,
                "inputSchema": ["type": "object", "properties": fields,
                                "required": required, "additionalProperties": false] as Object]
    }

    static var tools: [Object] {
        [
            tool("testrelay_status", "Describe the current login and local write filter.", required: []),
            tool("testrelay_run", "Run a trusted non-UI command in a write-filtered APFS copy. Shares the host desktop and read access.", required: ["argv"], command: true),
            tool("testrelay_demo", "Run a detached AppKit input check with no system pointer events.", required: [])
        ]
    }

    static func arguments(_ name: String, _ values: Object) throws -> [String] {
        guard let definition = tools.first(where: { $0["name"] as? String == name }),
              let schema = definition["inputSchema"] as? Object,
              let properties = schema["properties"] as? Object,
              let required = schema["required"] as? [String],
              Set(values.keys).isSubset(of: Set(properties.keys)),
              Set(required).isSubset(of: Set(values.keys)) else { throw Failure("Unknown tool or invalid arguments.") }
        var args = [name == "testrelay_status" ? "doctor" : String(name.dropFirst("testrelay_".count))]
        for key in values.keys.sorted() where key != "argv" {
            guard let value = values[key] as? String, !value.isEmpty, !value.hasPrefix("-") else { throw Failure("Invalid \(key).") }
            args += ["--" + key, value]
        }
        if values["argv"] != nil {
            guard let command = values["argv"] as? [String], !command.isEmpty else { throw Failure("Supply a nonempty argv array.") }
            args += ["--"] + command
        }
        return args
    }

    private static func invoke(_ args: [String], in directory: URL) throws -> Object {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = toolURL
        p.arguments = args
        p.currentDirectoryURL = directory
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        try p.run()
        var output = Data()
        while true {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            output.append(chunk)
            if output.count > 65536 { output = Data(output.suffix(65536)) }
        }
        p.waitUntilExit()
        let message = "Exit \(status(p))\n" + String(decoding: output, as: UTF8.self)
        return ["content": [["type": "text", "text": message]], "isError": status(p) != 0]
    }

    static func response(_ request: Object, in directory: URL) -> Object? {
        guard let id = request["id"] else { return nil }
        var reply: Object = ["jsonrpc": "2.0", "id": id]
        let params = request["params"] as? Object ?? [:]
        switch request["method"] as? String {
        case "initialize":
            let version = params["protocolVersion"] as? String ?? ""
            let supported = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
            reply["result"] = ["protocolVersion": supported.contains(version) ? version : "2025-11-25",
                               "capabilities": ["tools": ["listChanged": false]],
                               "serverInfo": ["name": "TestRelay", "version": "0.3.0"]] as Object
        case "ping": reply["result"] = Object()
        case "tools/list": reply["result"] = ["tools": tools]
        case "tools/call":
            do {
                let args = try arguments(params["name"] as? String ?? "", params["arguments"] as? Object ?? [:])
                reply["result"] = try invoke(args, in: directory)
            } catch { reply["error"] = ["code": -32602, "message": String(describing: error)] as Object }
        default: reply["error"] = ["code": -32601, "message": "Method not found"] as Object
        }
        return reply
    }

    static func serve(directory: URL) throws {
        while let line = readLine() {
            let result: Object
            if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object {
                guard let response = response(object, in: directory) else { continue }
                result = response
            } else {
                result = ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"] as Object]
            }
            var frame = try JSONSerialization.data(withJSONObject: result)
            frame.append(10)
            try FileHandle.standardOutput.write(contentsOf: frame)
        }
    }
}
