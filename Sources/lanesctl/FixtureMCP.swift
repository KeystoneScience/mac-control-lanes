import Darwin
import Foundation
import MCLContracts
import MCLProtocol

enum WireJSON {
    static func data<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return try encoder.encode(value)
    }
    static func value<T: Encodable>(_ item: T) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: data(item)) }
    static func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue) throws -> T { try JSONDecoder().decode(type, from: data(value)) }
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
        else if lane == "browser" || lane.hasPrefix("chrome") || lane.hasPrefix("profile:") || (lane == "fixture" && definition["lane"] == .string("browser")) { kind = .chrome }
        else { kind = .desktop }
        let context = SessionContext(clientID: "fixture", laneID: lane, laneKind: kind, allowForeground: false)
        let scenario = try definition["schema_version"].map { _ in try ScenarioFixture(definition, lane: kind) }
        return FixtureSession(provider: try makeProvider(scenario == nil ? definition : .object([:])), context: context, scenario: scenario)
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

    func listTools(context: SessionContext) -> [MCPToolDefinition] { CompactCatalog.tools(for: context.laneKind) }

    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) -> MCPCallResult {
        func result(_ summary: String, _ payload: JSONValue) -> MCPCallResult { .text(summary, structured: payload) }
        func refused(_ code: MCLErrorCode, _ message: String) -> MCPCallResult { .error(.init(code: code, message: message)) }
        if let response = calls[name] { return result("Fixture result", response) }
        let target = state["target"]?.stringValue ?? state["window"]?.stringValue ?? "fixture-window"
        let receipt = "fixture:\(target):\(revision)"
        let nodes = state["nodes"]?.arrayValue ?? []
        if let window = arguments["window"]?.stringValue, window != target { return refused(.staleRef, "Unknown fixture window") }
        switch name {
        case "status": return result("Status", .object(["fixture": .bool(true), "lane": .string(context.laneID), "status": state["status"] ?? .string("ready")]))
        case "manage" where arguments["op"] == .string("window.list"): return result("Windows", .object(["windows": .array([.string(target)])]))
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
            var fields: FixtureFields = ["window": .string(target), "receipt": .string(receipt), "nodes": .array(Array(selected.prefix(cap)))]
            if selected.count > cap { fields["more"] = .bool(true) }
            return result("Nodes", .object(fields))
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
            return result("Applied", .object(["applied": .int(Int64(steps.count)), "revision": .int(Int64(revision))]))
        case "browser_tabs" where arguments["action"] == .string("list"): return result("Tabs", .object(["tabs": state["tabs"] ?? .array([])]))
        default: return refused(.unsupported, "No implementation or canned result for this fixture tool")
        }
    }
}

struct FixtureSession {
    let provider: any MCPToolExecutorProtocol
    let context: SessionContext
    let scenario: ScenarioFixture?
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
            guard !initialized else { return try error(id, -32600, "Already initialized") }
            guard params["protocolVersion"]?.stringValue != nil, params["capabilities"]?.objectValue != nil,
                  params["clientInfo"]?["name"]?.stringValue != nil, params["clientInfo"]?["version"]?.stringValue != nil else {
                return try error(id, -32602, "Expected protocolVersion, capabilities and clientInfo")
            }
            initialized = true
            result = .object(["protocolVersion": .string(MCLConstants.mcpProtocolVersion), "capabilities": .object(["tools": .object([:])]), "serverInfo": .object(["name": .string("lanesctl-fixture"), "version": .string(MCLConstants.contractVersion)]), "instructions": .string(CompactCatalog.instructions)])
        case "ping": result = .object([:])
        case "benchmark/prepareTurn", "benchmark/state":
            guard let scenario else { return try error(id, -32601, "No benchmark scenario") }
            guard initialized else { return try error(id, -32002, "Initialize first") }
            if method == "benchmark/state" {
                guard params.isEmpty else { return try error(id, -32602, "Expected empty params") }
                result = .object(["state": await scenario.state])
            } else {
                do { try await scenario.prepare(params) } catch let failure { return try error(id, -32602, String(describing: failure)) }
                result = .object(["ok": .bool(true)])
            }
        case "tools/list", "tools/call":
            guard initialized else { return try error(id, -32002, "Initialize first") }
            if method == "tools/list" { result = .object(["tools": try WireJSON.value(CompactCatalog.tools(for: context.laneKind))]) }
            else {
                guard params.keys.allSatisfy({ ["name", "arguments", "_meta"].contains($0) }), let name = params["name"]?.stringValue,
                      let args = (params["arguments"] ?? .object([:])).objectValue else { return try error(id, -32602, "Expected tool name and arguments") }
                do {
                    if let scenario { result = try await WireJSON.value(scenario.call(name, args)) }
                    else {
                        try SchemaValidator.validate(name: name, arguments: args, lane: context.laneKind)
                        result = try await WireJSON.value(provider.callTool(name: name, arguments: args, context: context))
                    }
                } catch let failure as MCLError { return try error(id, -32602, failure.message) }
            }
        default: return try error(id, -32601, "Method not found")
        }
        return try WireJSON.data(JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
    }

    private func parseError(_ message: String = "Parse error") throws -> Data { try WireJSON.data(JSONValue.object(["jsonrpc": .string("2.0"), "id": .null, "error": .object(["code": .int(-32700), "message": .string(message)])])) }

    mutating func serve() async throws {
        var pending = Data(), dropping = false
        func emit(_ data: Data) throws { var line = data; line.append(10); try FileHandle.standardOutput.write(contentsOf: line) }
        while true {
            guard let chunk = try SocketRelay.readSome(STDIN_FILENO) else { continue }
            if chunk.isEmpty { if !pending.isEmpty { try emit(parseError("Unterminated frame")) }; return }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 10), end = newline ?? chunk.endIndex
                if !dropping {
                    if end - start > MCPStdioServer.maxFrameBytes - pending.count {
                        pending.removeAll(); dropping = true; try emit(parseError("Frame exceeds 4 MiB"))
                    } else { pending.append(contentsOf: chunk[start..<end]) }
                }
                guard let newline else { break }
                if !dropping, let reply = try await response(pending) { try emit(reply) }
                pending.removeAll(); dropping = false; start = chunk.index(after: newline)
            }
        }
    }
}
