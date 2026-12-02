#if MCL_INTEGRATED_TRANSPORTS
import AppKit
import Foundation
import MCLContracts
import MCLProtocol

@MainActor final class HostSocketService: NSObject {
    typealias ResolveLane = @Sendable (String) -> LaneKind?
    private let runtime: BrokerRuntime
    private let listener: UnixSocketServer
    private let resolveLane: ResolveLane
    private var acceptTask: Task<Void, Never>?
    private var clients: [UUID: Task<Void, Never>] = [:]

    init(runtime: BrokerRuntime, path: String, resolveLane: @escaping ResolveLane = { $0 == "desktop" ? .desktop : nil }) throws {
        guard runtime.state.snapshot().role == .host else { throw BrokerState.denied }
        self.runtime = runtime
        self.resolveLane = resolveLane
        let state = runtime.state
        listener = try UnixSocketServer(path: path) { id, token, lane, _ in
            resolveLane(lane ?? "desktop") != nil && state.authenticate(clientID: id, token: token)
        }
        super.init()
    }

    static func defaultPath() throws -> String {
        if let directory = ProcessInfo.processInfo.environment["MCL_STATE_DIR"] { return (directory as NSString).appendingPathComponent("broker.sock") }
        return try UnixSocketIPC.socketPath()
    }

    func start() {
        guard acceptTask == nil else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(stop), name: NSApplication.willTerminateNotification, object: nil)
        acceptTask = Task {
            while !Task.isCancelled {
                do {
                    let socket = try await listener.accept()
                    let laneID = socket.requestedLane ?? "desktop"
                    guard clients.count < 64, let id = UUID(uuidString: socket.clientID), let lane = resolveLane(laneID),
                          let connection = try? runtime.acceptVerifiedClient(id: id, lane: lane, laneID: laneID, surface: socket.requestedSurface ?? .compact) else {
                        socket.close(); continue
                    }
                    let key = UUID()
                    clients[key] = Task {
                        let context = SessionContext(clientID: id.uuidString, laneID: laneID, laneKind: lane, surface: socket.requestedSurface ?? .compact)
                        let server = MCPStdioServer(context: context, executor: connection)
                        try? await server.run(read: {
                            guard let message = try await socket.receive() else { return nil }
                            return try JSONEncoder().encode(message) + Data([10])
                        }, write: { frame in try await socket.send(JSONDecoder().decode(JSONValue.self, from: frame)) })
                        socket.close()
                        await connection.close()
                        clients.removeValue(forKey: key)
                    }
                } catch { if !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) } }
            }
        }
    }

    @objc func stop() {
        NotificationCenter.default.removeObserver(self)
        acceptTask?.cancel(); listener.close(); acceptTask = nil
        for task in clients.values { task.cancel() }
    }

    static func probeIsolatedSocket(runtime: BrokerRuntime) async throws {
        let manager = FileManager.default
        let directory = URL(fileURLWithPath: "/private/tmp/mcl-test-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let credential = try runtime.state.approveClient()
        let path = directory.appendingPathComponent("test.sock").path
        let host = try HostSocketService(runtime: runtime, path: path)
        host.start()
        defer { host.stop() }
        let socket = try await UnixSocketClient.connect(path: path, clientID: credential.id.uuidString, token: credential.token)
        let watchdog = Task { try await Task.sleep(for: .seconds(5)); socket.close() }
        defer { watchdog.cancel(); socket.close() }
        func request(_ id: Int64, _ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
            try await socket.send(.object(["jsonrpc": .string("2.0"), "id": .int(id), "method": .string(method), "params": .object(params)]))
            guard let reply = try await socket.receive(), reply["id"] == .int(id), let result = reply["result"] else {
                throw MCLError(code: .internalError, message: "Synthetic host IPC request failed.")
            }
            return result
        }
        _ = try await request(1, "initialize", ["protocolVersion": .string(MCLConstants.mcpProtocolVersion), "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("self-test"), "version": .string("1")])])
        try await socket.send(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
        let params: [String: JSONValue] = ["name": .string("status"), "arguments": .object([:])]
        let result = try await request(2, "tools/call", params)
        try runtime.state.revoke()
        let revoked = try await request(3, "tools/call", params)
        guard result["structuredContent"]?["activeSessions"] == .int(1), revoked["structuredContent"]?["error"] == .string("unauthorized") else {
            throw MCLError(code: .internalError, message: "Synthetic host session did not enforce revocation.")
        }
    }
}
#endif
