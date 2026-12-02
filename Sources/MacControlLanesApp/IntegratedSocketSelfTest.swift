#if MCL_INTEGRATED_TRANSPORTS
import Foundation
import MCLContracts
import MCLDesktopObserve
import MCLProtocol

@MainActor enum IntegratedSocketSelfTest {
    private struct Peer {
        let socket: UnixSocketConnection
        func request(_ id: Int64, _ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
            try await socket.send(.object(["jsonrpc": .string("2.0"), "id": .int(id), "method": .string(method), "params": .object(params)]))
            guard let reply = try await socket.receive(), reply["id"] == .int(id), let result = reply["result"] else { throw failure }
            return result
        }
        func initialize() async throws -> JSONValue {
            let result = try await request(1, "initialize", ["protocolVersion": .string(MCLConstants.mcpProtocolVersion), "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("integration-test"), "version": .string("1")])])
            guard result["protocolVersion"] == .string(MCLConstants.mcpProtocolVersion) else { throw failure }
            try await socket.send(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
            guard let tools = try await request(2, "tools/list", [:])["tools"]?.arrayValue else { throw failure }
            return .array(try tools.map { guard let name = $0["name"] else { throw failure }; return name })
        }
        func call(_ id: Int64, _ name: String, _ args: [String: JSONValue] = [:]) async throws -> JSONValue {
            let result = try await request(id, "tools/call", ["name": .string(name), "arguments": .object(args)])
            guard let fields = result["structuredContent"] else { throw failure }; return fields
        }
    }

    private nonisolated static var failure: MCLError { MCLError(code: .internalError, message: "Integrated socket self-test failed.") }

    static func run() async throws -> [String: JSONValue] {
        let lanes: [String: LaneKind] = ["desktop": .desktop, "unified": .unified, "chrome": .chrome, "chrome-headless": .chromeHeadless,
            "chrome-work": .chrome, "profile:work": .chrome, "chrome-headless-test": .chromeHeadless, "worker:test": .chromeHeadless,
            "vm:guest": .vm, "remote:studio": .remote]
        guard lanes.allSatisfy({ HostSocketService.laneKind($0.key) == $0.value }),
              ["", "chrome-", "vm:", "remote:../a", "profile:a:b", "worker:/tmp"].allSatisfy({ HostSocketService.laneKind($0) == nil }) else { throw failure }
        let manager = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/mcl-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }
        let profile = root.appendingPathComponent("fixture/Default", isDirectory: true)
        try manager.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let registry = root.appendingPathComponent("browser-lanes.json")
        let config: JSONValue = .object(["profiles": .object(["fixture": .object(["root": .string(profile.deletingLastPathComponent().path), "directory": .string("Default")])])])
        try JSONEncoder().encode(config).write(to: registry)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: registry.path)
        let oracle = SessionOracle { nil }, permissions = PermissionProbe { .init(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown) }
        let vmRoot = root.appendingPathComponent("vms")
        let deps = try BrokerDependencies.integrated(directory: root, role: .host, oracle: oracle, permissions: permissions, vmRoot: vmRoot)
        let runtime = try BrokerRuntime(directory: root, role: .host, dependencies: deps)
        let configRoot = URL(fileURLWithPath: "/tmp").appendingPathComponent(root.lastPathComponent).appendingPathComponent("config")
        let tokenFile = configRoot.appendingPathComponent("clients/lanesctl.token")
        try runtime.state.pairLocalCLI(config: configRoot)
        func readToken() throws -> String { try String(contentsOf: tokenFile, encoding: .utf8).trimmingCharacters(in: .newlines) }
        let token = try readToken()
        guard try manager.attributesOfItem(atPath: tokenFile.path)[.posixPermissions] as? Int == 0o600 else { throw failure }
        let path = root.appendingPathComponent("test.sock").path
        let service = try HostSocketService(runtime: runtime, path: path)
        service.start(); defer { service.stop() }
        func peer(_ lane: String) async throws -> Peer {
            try await Peer(socket: UnixSocketClient.connect(path: path, clientID: "lanesctl", token: token, lane: lane))
        }
        let desktop = try await peer("desktop"); defer { desktop.socket.close() }
        let browser = try await peer("profile:fixture"); defer { browser.socket.close() }
        let watchdog = Task { try await Task.sleep(for: .seconds(5)); desktop.socket.close(); browser.socket.close() }
        defer { watchdog.cancel() }
        let desktopNames = try await desktop.initialize(), browserNames = try await browser.initialize()
        let status = try await desktop.call(3, "status"), offline = try await browser.call(3, "chrome_profile_auth_status", ["site": .string("example.com")])
        let invalidAct = try await desktop.call(4, "act", ["receipt": .string("never-sent-to-driver"), "steps": .object(["op": .string("click")])])
        let foreground = try await desktop.call(5, "observe", ["window": .string("no-live-window"), "foreground": .bool(true)])
        let mutation: [String: JSONValue] = ["receipt": .string("not-dispatched"), "steps": .object(["op": .string("click"), "at": .string("node")])]
        try runtime.state.setPaused(true)
        let paused = try await desktop.call(6, "act", mutation), pausedBrowser = try await browser.call(4, "browser_tabs", ["action": .string("new")])
        try runtime.state.setPaused(false)
        let resumed = try await desktop.call(7, "status")
        try runtime.state.pairLocalCLI(config: configRoot)
        let replacement = try readToken()
        guard token != replacement, runtime.state.snapshot().pairedClients == 1,
              (try? await peer("desktop")) == nil else { throw failure }
        let next = try await UnixSocketClient.connect(path: path, clientID: "lanesctl", token: replacement, lane: "desktop")
        defer { next.close() }
        _ = try await Peer(socket: next).initialize()
        try runtime.state.revoke()
        guard (try? await UnixSocketClient.connect(path: path, clientID: "lanesctl", token: replacement)) == nil else { throw failure }
        let revoked = try await desktop.call(8, "act", mutation), revokedBrowser = try await browser.call(5, "browser_tabs", ["action": .string("new")])
        let guestRoot = root.appendingPathComponent("guest"), forbiddenVMRoot = guestRoot.appendingPathComponent("must-not-exist")
        let guestDeps = try BrokerDependencies.integrated(directory: guestRoot, role: .guest, oracle: oracle, permissions: permissions, vmRoot: forbiddenVMRoot)
        let guest = try BrokerRuntime(directory: guestRoot, role: .guest, dependencies: guestDeps)
        try await GuestService.probeSocketPair(runtime: guest)
        let local = SessionContext(clientID: "direct-test", laneID: "desktop", laneKind: .desktop)
        let direct = await guestDeps.toolExecutor.callTool(name: "status", arguments: ["extra": .bool(true)], context: local)
        guard desktopNames == .array(CompactCatalog.desktopTools().map { .string($0.name) }), browserNames == .array(CompactCatalog.browserTools().map { .string($0.name) }),
              status["activeSessions"] == .int(2), status["sessionState"] == .string("unknown"), resumed["activeSessions"] == .int(2),
              offline["metadata_only_not_live_login"] == .bool(true), offline["profile_count"] == .int(1),
              invalidAct["error"] == .string("invalid_request"), foreground["error"] == .string("foreground_disallowed"),
              [paused, pausedBrowser, revoked, revokedBrowser].allSatisfy({ $0["error"] == .string("unauthorized") }),
              direct.structuredContent?["error"] == .string("invalid_request"), !manager.fileExists(atPath: forbiddenVMRoot.path) else { throw failure }
        return ["desktop": desktopNames, "browser": browserNames, "status": status, "invalidAct": invalidAct, "foregroundObserve": foreground,
                "pausedAct": paused, "revokedAct": revoked, "pausedBrowser": pausedBrowser, "revokedBrowser": revokedBrowser,
                "offlineProfileCount": offline["profile_count"] ?? .null, "localCLIPairRotateRevoke": .bool(true)]
    }
}
#endif
