import Darwin
import Foundation
import MCLContracts

public struct MCPStdioServer: Sendable {
    public static let maxFrameBytes = 4 * 1024 * 1024
    public typealias Read = @Sendable () async throws -> Data?
    public typealias Write = @Sendable (Data) async throws -> Void
    public typealias Handler = @Sendable (String, [String: JSONValue], SessionContext) async -> MCPCallResult
    public typealias MethodHandler = @Sendable ([String: JSONValue], SessionContext) async throws -> JSONValue

    private let context: SessionContext
    private let handler: Handler
    private let methods: [String: MethodHandler]
    private let available: @Sendable () async -> Set<String>

    public init(context: SessionContext, executor: any MCPToolExecutorProtocol, methods: [String: MethodHandler] = [:]) {
        self.context = context
        self.methods = methods
        handler = { await executor.callTool(name: $0, arguments: $1, context: $2) }
        available = { Set(await executor.listTools(context: context).map(\.name)) }
    }

    public init(context: SessionContext, methods: [String: MethodHandler] = [:], handler: @escaping Handler) {
        self.context = context
        self.methods = methods
        self.handler = handler
        available = { Set(CompactCatalog.tools(for: context.laneKind).map(\.name)) }
    }

    public func run(read: Read, write: @escaping Write) async throws {
        guard context.surface == .compact else { throw MCLError(code: .unsupported, message: "Use the compatibility endpoint for this surface.") }
        let names = await available()
        let session = RPCSession(context: context, tools: CompactCatalog.tools(for: context.laneKind).filter { names.contains($0.name) }, handler: handler, methods: methods, output: RPCOutput(write: write))
        var frame = Data(), dropping = false
        do {
            while let chunk = try await read() {
                try Task.checkCancellation()
                var start = chunk.startIndex
                while start < chunk.endIndex {
                    let newline = chunk[start...].firstIndex(of: 10)
                    let end = newline ?? chunk.endIndex
                    if !dropping {
                        if end - start > Self.maxFrameBytes - frame.count {
                            frame.removeAll(keepingCapacity: false); dropping = true
                            try await session.fault(-32600, "Frame exceeds 4 MiB")
                        } else { frame.append(contentsOf: chunk[start..<end]) }
                    }
                    guard let newline else { break }
                    if !dropping { try await session.receive(frame) }
                    frame.removeAll(keepingCapacity: false); dropping = false
                    start = chunk.index(after: newline)
                }
            }
            if !frame.isEmpty { try await session.fault(-32700, "Unterminated frame") }
            try await withTaskCancellationHandler {
                try await session.finish()
                try Task.checkCancellation()
            } onCancel: { Task { await session.cancel() } }
        } catch {
            await session.cancel(); throw error
        }
    }

    public func run(input: AsyncStream<Data>, write: @escaping Write) async throws {
        let reader = StreamReader(input)
        try await run(read: { await reader.next() }, write: write)
    }

    public func runStdio(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) async throws {
        let reader = DispatchQueue(label: "mcl.stdio.read"), writer = DispatchQueue(label: "mcl.stdio.write")
        try await run(read: {
            try await withCheckedThrowingContinuation { continuation in reader.async {
                var bytes = [UInt8](repeating: 0, count: 16_384)
                var count: Int
                repeat { count = bytes.withUnsafeMutableBytes { Darwin.read(input.fileDescriptor, $0.baseAddress, $0.count) } } while count < 0 && errno == EINTR
                if count < 0 { continuation.resume(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
                else { continuation.resume(returning: count == 0 ? nil : Data(bytes.prefix(count))) }
            } }
        }, write: { bytes in
            try await withCheckedThrowingContinuation { continuation in writer.async {
                continuation.resume(with: Result { try output.write(contentsOf: bytes) })
            } }
        })
    }
}

private actor StreamReader {
    private var iterator: AsyncStream<Data>.Iterator
    init(_ stream: AsyncStream<Data>) { iterator = stream.makeAsyncIterator() }
    func next() async -> Data? {
        var local = iterator
        let chunk = await local.next(isolation: self); iterator = local
        return chunk
    }
}

private struct RPCReply<Body: Encodable>: Encodable {
    let jsonrpc = "2.0"
    let id: JSONValue
    let result: Body?
    let error: RPCFault?
}

private struct RPCFault: Encodable {
    let code: Int
    let message: String
    let data: JSONValue?
}

private actor RPCOutput {
    private let write: MCPStdioServer.Write
    private var tail: Task<Void, Error>?
    init(write: @escaping MCPStdioServer.Write) { self.write = write }

    func result<Body: Encodable & Sendable>(_ body: Body, id: JSONValue) async throws {
        guard let data = try? Self.encode(RPCReply(id: id, result: body, error: nil)) else {
            try await fault(-32603, "Unencodable response", id: id); return
        }
        guard data.count <= MCPStdioServer.maxFrameBytes else {
            try await fault(-32603, "Response exceeds 4 MiB", id: id); return
        }
        try await emit(data)
    }

    func fault(_ code: Int, _ message: String, id: JSONValue = .null, data: JSONValue? = nil) async throws {
        let frame = try Self.encode(RPCReply<JSONValue>(id: id, result: nil, error: RPCFault(code: code, message: message, data: data)))
        if frame.count > MCPStdioServer.maxFrameBytes {
            try await fault(-32600, "Request ID exceeds response budget"); return
        }
        try await emit(frame)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func emit(_ frame: Data) async throws {
        var bytes = frame; bytes.append(10)
        let task = Task { [tail, write, bytes] in try await tail?.value; try await write(bytes) }
        tail = task
        try await task.value
    }
}

private actor RPCSession {
    typealias Fields = [String: JSONValue]
    enum Phase { case new, negotiated, ready }
    private let context: SessionContext, tools: [MCPToolDefinition], handler: MCPStdioServer.Handler, output: RPCOutput
    private let methods: [String: MCPStdioServer.MethodHandler]
    private var phase = Phase.new
    private var pending: [JSONValue: (UUID, Task<Void, Never>)] = [:]
    private var writeError: Error?

    init(context: SessionContext, tools: [MCPToolDefinition], handler: @escaping MCPStdioServer.Handler, methods: [String: MCPStdioServer.MethodHandler], output: RPCOutput) {
        self.context = context; self.tools = tools; self.handler = handler; self.methods = methods; self.output = output
    }

    func fault(_ code: Int, _ message: String) async throws { try await output.fault(code, message) }

    func receive(_ frame: Data) async throws {
        if let writeError { throw writeError }
        guard let value = WireJSON.decode(frame) else {
            try await fault(-32700, "Parse error"); return
        }
        guard let request = value.objectValue, request["jsonrpc"] == .string("2.0"), let method = request["method"]?.stringValue,
              request["result"] == nil, request["error"] == nil else { try await fault(-32600, "Invalid request"); return }
        let params = request["params"]?.objectValue ?? [:]
        let validParams = request["params"] == nil || request["params"]?.objectValue != nil
        guard let id = request["id"] else {
            guard validParams else { return }
            if method == "notifications/initialized", phase == .negotiated { phase = .ready }
            if method == "notifications/cancelled", let target = params["requestId"] { pending[target]?.1.cancel() }
            return
        }
        switch id { case .int, .string: break; default: try await fault(-32600, "Invalid request ID"); return }
        guard validParams else { try await output.fault(-32602, "Expected object params", id: id); return }
        guard pending[id] == nil else { try await output.fault(-32600, "Duplicate in-flight ID", id: id); return }
        switch method {
        case "ping": try await output.result(JSONValue.object([:]), id: id)
        case "initialize":
            guard phase == .new else { try await output.fault(-32600, "Already initialized", id: id); return }
            guard params["protocolVersion"]?.stringValue != nil, params["capabilities"]?.objectValue != nil,
                  params["clientInfo"]?["name"]?.stringValue != nil, params["clientInfo"]?["version"]?.stringValue != nil else {
                try await output.fault(-32602, "Expected protocolVersion, capabilities and clientInfo", id: id); return
            }
            phase = .negotiated
            try await output.result(JSONValue.object(["protocolVersion": .string(MCLConstants.mcpProtocolVersion),
                "capabilities": .object(["tools": .object([:])]), "instructions": .string(CompactCatalog.instructions),
                "serverInfo": .object(["name": .string("mac-control-lanes"), "version": .string(MCLConstants.contractVersion)])]), id: id)
        case "tools/list", "tools/call":
            guard phase == .ready else { try await output.fault(-32600, "Initialization incomplete", id: id); return }
            if method == "tools/list" {
                guard params.keys.allSatisfy({ $0 == "_meta" }) else { try await output.fault(-32602, "Unknown catalog cursor or parameter", id: id); return }
                try await output.result(["tools": tools], id: id); return
            }
            guard let name = params["name"]?.stringValue, params.keys.allSatisfy({ ["name", "arguments", "_meta"].contains($0) }),
                  params["arguments"] == nil || params["arguments"]?.objectValue != nil else {
                try await output.fault(-32602, "Expected tool name and object arguments", id: id); return
            }
            let arguments = params["arguments"]?.objectValue ?? [:]
            guard tools.contains(where: { $0.name == name }) else {
                try await output.fault(-32602, "Unknown tool for this lane", id: id); return
            }
            do {
                try SchemaValidator.validate(name: name, arguments: arguments, lane: context.laneKind)
            } catch let error as MCLError {
                try await output.result(MCPCallResult.error(error), id: id); return
            }
            try await dispatch(id: id) { [handler, context] in await handler(name, arguments, context) }
        default:
            guard let methodHandler = methods[method] else { try await output.fault(-32601, "Method not found", id: id); return }
            guard phase == .ready else { try await output.fault(-32600, "Initialization incomplete", id: id); return }
            try await dispatch(id: id) { [context] in try await methodHandler(params, context) }
        }
    }

    private func dispatch<Body: Encodable & Sendable>(id: JSONValue, operation: @escaping @Sendable () async throws -> Body) async throws {
        guard pending.count < 32 else { try await output.fault(-32000, "Too many outstanding calls", id: id); return }
        let ticket = UUID()
        pending[id] = (ticket, Task {
            defer { if pending[id]?.0 == ticket { pending.removeValue(forKey: id) } }
            guard !Task.isCancelled else { return }
            do {
                let result: Body
                do { result = try await operation() } catch {
                    guard !Task.isCancelled else { return }
                    if let error = error as? MCLError, error.code == .invalidRequest {
                        try await output.fault(-32602, error.message, id: id)
                    } else { try await output.fault(-32603, "Method failed", id: id) }
                    return
                }
                guard !Task.isCancelled else { return }
                try await output.result(result, id: id)
            } catch { writeError = error }
        })
    }
    func finish() async throws {
        for (_, task) in pending.values where !task.isCancelled { await task.value }
        if let writeError { throw writeError }
    }
    func cancel() {
        for (_, task) in pending.values { task.cancel() }; pending.removeAll()
    }
}
