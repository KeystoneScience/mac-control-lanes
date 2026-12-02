import Darwin
import Foundation
import MCLContracts

enum WireJSON {
    static func data<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return try encoder.encode(value)
    }
    static func value<T: Encodable>(_ item: T) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: data(item)) }
    static func text(_ value: JSONValue) -> String { (try? String(decoding: data(value), as: UTF8.self)) ?? "null" }
}

enum StandaloneProviderFactory {
    typealias MakeProvider = (JSONValue) throws -> any MCPToolExecutorProtocol

    static func fixture(_ path: String?, lane: String, makeProvider: MakeProvider = { try FixtureProvider(definition: $0) }) throws -> FixtureSession {
        var definition: JSONValue = .object([:])
        if let path, path != "catalog", path != "builtin" {
            guard let data = try RuntimePaths.readFile(path, limit: SocketRelay.limit) else { throw CLIError("Missing fixture file") }
            definition = try JSONDecoder().decode(JSONValue.self, from: data)
            guard definition.objectValue != nil else { throw CLIError("Expected a fixture JSON object") }
        }
        let kind: LaneKind
        if lane == "unified" { kind = .unified }
        else if lane.hasPrefix("worker:") || lane.contains("chrome-headless") { kind = .chromeHeadless }
        else if lane == "browser" || lane.hasPrefix("chrome") || lane.hasPrefix("profile:") || definition["lane"] == .string("browser") { kind = .chrome }
        else { kind = .desktop }
        let context = SessionContext(clientID: "fixture", laneID: lane, laneKind: kind, allowForeground: false)
        return FixtureSession(provider: try makeProvider(definition), context: context)
    }
}

private actor FixtureProvider: MCPToolExecutorProtocol {
    var state: [String: JSONValue]
    let calls: [String: JSONValue]
    var revision = 1

    init(definition: JSONValue) throws {
        let initial = definition["initial_state"] ?? definition["state"] ?? definition
        guard let state = initial.objectValue, let calls = (definition["calls"] ?? .object([:])).objectValue else { throw CLIError("Fixture state and calls must be objects") }
        self.state = state; self.calls = calls
    }

    func listTools(context: SessionContext) -> [MCPToolDefinition] { FixtureCatalog.tools(for: context.laneKind) }

    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) -> MCPCallResult {
        func result(_ payload: JSONValue) -> MCPCallResult { .text(WireJSON.text(payload), structured: payload) }
        func refused(_ code: MCLErrorCode, _ message: String) -> MCPCallResult { .error(.init(code: code, message: message)) }
        if let response = calls[name] { return result(response) }
        let target = state["target"]?.stringValue ?? state["window"]?.stringValue ?? "fixture-window"
        let receipt = "fixture:\(target):\(revision)"
        let nodes = state["nodes"]?.arrayValue ?? []
        if let window = arguments["window"]?.stringValue, window != target { return refused(.staleRef, "Unknown fixture window") }
        switch name {
        case "status": return result(.object(["fixture": .bool(true), "lane": .string(context.laneID), "status": state["status"] ?? .string("ready")]))
        case "manage" where arguments["op"] == .string("window.list"): return result(.object(["windows": .array([.string(target)])]))
        case "observe", "browser_snapshot", "browser_find":
            let find = arguments["find"]?.objectValue ?? arguments
            let query = find["text"]?.stringValue ?? find["name"]?.stringValue
            let selected = nodes.filter { node in
                guard let fields = node.objectValue, fields["secure"] != .bool(true), fields["visible"] != .bool(false) else { return false }
                if let role = find["role"], fields["role"] != role { return false }
                return query.map { (fields["label"]?.stringValue ?? "").localizedCaseInsensitiveContains($0) } ?? true
            }
            let cap: Int
            if case .int(let limit) = arguments["limit"] { cap = Int(min(100, max(1, limit))) } else { cap = 20 }
            return result(.object(["window": .string(target), "receipt": .string(receipt), "nodes": .array(Array(selected.prefix(cap))), "more": .bool(selected.count > cap)]))
        case "act":
            guard arguments["receipt"] == .string(receipt) else { return refused(.staleRef, "Reobserve the fixture window") }
            guard let raw = arguments["steps"] else { return refused(.invalidRequest, "Missing steps") }; let steps = raw.arrayValue ?? [raw]
            guard (1...MCLConstants.maxBatchSteps).contains(steps.count) else { return refused(.invalidRequest, "Expected 1...8 steps") }
            var updated = nodes
            for step in steps {
                guard step["op"] == .string("set_value"), let ref = step["ref"]?.stringValue, let value = step["value"],
                      updated.filter({ $0["ref"] == .string(ref) }).count == 1,
                      let index = updated.firstIndex(where: { $0["ref"] == .string(ref) }), var fields = updated[index].objectValue else { return refused(.notApplicable, "Fixture supports set_value on unique nodes only") }
                guard fields["secure"] != .bool(true), fields["visible"] != .bool(false), fields["enabled"] != .bool(false) else { return refused(.protectedSurface, "Fixture node is not editable") }
                fields["value"] = value; updated[index] = .object(fields)
            }
            state["nodes"] = .array(updated); revision += 1
            return result(.object(["applied": .int(Int64(steps.count)), "revision": .int(Int64(revision))]))
        case "browser_tabs" where arguments["action"] == .string("list"): return result(.object(["tabs": state["tabs"] ?? .array([])]))
        default: return refused(.unsupported, "No implementation or canned result for this fixture tool")
        }
    }
}

struct FixtureSession {
    let provider: any MCPToolExecutorProtocol
    let context: SessionContext
    private(set) var initialized = false

    mutating func response(_ data: Data) async throws -> Data? {
        let request: JSONValue
        func error(_ id: JSONValue, _ code: Int64, _ message: String) throws -> Data {
            try WireJSON.data(JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .int(code), "message": .string(message)])]))
        }
        do { request = try JSONDecoder().decode(JSONValue.self, from: data) } catch { return try self.parseError() }
        let id = request["id"]
        switch id { case .some(.string), .some(.int), .none: break; default: return try error(.null, -32600, "Invalid request id") }
        guard request["jsonrpc"] == .string("2.0"), let method = request["method"]?.stringValue else { return try error(.null, -32600, "Invalid request") }
        guard let id else { return nil }
        guard let params = (request["params"] ?? .object([:])).objectValue else { return try error(id, -32602, "Expected params object") }
        let result: JSONValue
        switch method {
        case "initialize":
            guard !initialized else { return try error(id, -32600, "Already initialized") }; initialized = true
            result = .object(["protocolVersion": .string(MCLConstants.mcpProtocolVersion), "capabilities": .object(["tools": .object([:])]), "serverInfo": .object(["name": .string("lanesctl-fixture"), "version": .string(MCLConstants.contractVersion)]), "instructions": .string("Offline fixture only. Observe before acting; no host access.")])
        case "ping": result = .object([:])
        case "tools/list", "tools/call":
            guard initialized else { return try error(id, -32002, "Initialize first") }
            let tools = await provider.listTools(context: context)
            if method == "tools/list" { result = .object(["tools": try WireJSON.value(tools)]) }
            else {
                guard let name = params["name"]?.stringValue, let tool = tools.first(where: { $0.name == name }), let args = (params["arguments"] ?? .object([:])).objectValue,
                      Self.accepts(.object(args), schema: tool.inputSchema) else { return try error(id, -32602, "Invalid fixture tool or arguments") }
                result = try await WireJSON.value(provider.callTool(name: name, arguments: args, context: context))
            }
        default: return try error(id, -32601, "Method not found")
        }
        return try WireJSON.data(JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
    }

    private func parseError() throws -> Data { try WireJSON.data(JSONValue.object(["jsonrpc": .string("2.0"), "id": .null, "error": .object(["code": .int(-32700), "message": .string("Parse error")])])) }

    private static func accepts(_ value: JSONValue, schema: JSONValue, definitions: JSONValue? = nil) -> Bool {
        let defs = definitions ?? schema["$defs"]
        if let ref = schema["$ref"]?.stringValue { guard ref.hasPrefix("#/$defs/"), let target = defs?[String(ref.dropFirst(8))] else { return false }; return accepts(value, schema: target, definitions: defs) }
        if let options = schema["oneOf"]?.arrayValue { return options.filter { accepts(value, schema: $0, definitions: defs) }.count == 1 }
        if let choices = schema["enum"]?.arrayValue { return choices.contains(value) }
        let type: String
        switch value { case .null: type = "null"; case .bool: type = "boolean"; case .string: type = "string"; case .int: type = "integer"; case .double: type = "number"; case .array: type = "array"; case .object: type = "object" }
        let types = schema["type"]?.arrayValue ?? [schema["type"] ?? .null]
        guard types.contains(.string(type)) || (type == "integer" && types.contains(.string("number"))) else { return false }
        if let fields = value.objectValue {
            let props = schema["properties"]?.objectValue ?? [:]
            if let required = schema["required"]?.arrayValue, !required.allSatisfy({ fields[$0.stringValue ?? ""] != nil }) { return false }
            return fields.allSatisfy { key, item in props[key].map { accepts(item, schema: $0, definitions: defs) } ?? (schema["additionalProperties"] != .bool(false)) }
        }
        if let array = value.arrayValue {
            if array.count < (schema["minItems"]?.intValue ?? 0) || array.count > (schema["maxItems"]?.intValue ?? Int.max) { return false }
            if let item = schema["items"] { return array.allSatisfy { accepts($0, schema: item, definitions: defs) } }
        }
        return true
    }

    mutating func serve() async throws {
        var pending = Data()
        while true {
            guard let chunk = try SocketRelay.readSome(STDIN_FILENO) else { continue }
            pending.append(chunk)
            while let end = pending.firstIndex(of: 10) ?? (chunk.isEmpty && !pending.isEmpty ? pending.endIndex : nil) {
                let line = pending[..<end]; guard line.count <= SocketRelay.limit else { throw CLIError("Fixture request exceeds 4 MiB") }
                if var reply = try await response(line) { reply.append(10); try FileHandle.standardOutput.write(contentsOf: reply) }
                pending.removeFirst(end - pending.startIndex + (end == pending.endIndex ? 0 : 1))
            }
            guard pending.count <= SocketRelay.limit else { throw CLIError("Fixture request exceeds 4 MiB") }; if chunk.isEmpty { return }
        }
    }
}
