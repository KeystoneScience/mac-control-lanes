import Foundation
import MCLContracts
import Observation
import Synchronization

struct BrokerDependencies: Sendable {
    let observer: any DesktopObserverProtocol
    let input: any DesktopInputProtocol
    let browser: any BrowserEngineProtocol
    let vm: any VMSupervisorProtocol
    let router: any AppRouterProtocol
    let toolExecutor: any MCPToolExecutorProtocol
}

enum BrokerRole: String, Sendable { case host, guest }

enum BrokerEvent: String, Sendable {
    case started, paused, resumed, paired, revoked, revokedAll, connected, disconnected, refused
}

struct BrokerActivity: Sendable {
    let time: Date
    let event: BrokerEvent
}

private struct ActivityRing: Sendable {
    static let capacity = 48
    private var entries: [BrokerActivity] = []
    private var oldest = 0

    mutating func append(_ event: BrokerEvent) {
        let entry = BrokerActivity(time: .now, event: event)
        if entries.count < Self.capacity { entries.append(entry) } else {
            entries[oldest] = entry
            oldest = (oldest + 1) % Self.capacity
        }
    }

    var chronological: [BrokerActivity] {
        guard oldest != 0 else { return entries }
        return Array(entries[oldest...] + entries[..<oldest])
    }
}

struct BrokerSnapshot: Sendable {
    var isPaused = false
    var activeSessions = 0
    var pairedClients = 0
    var allowForegroundDefault = true
    let role: BrokerRole
    var sessionState: GUISessionState = .unknown
    var permissions = PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown)
    var vm: VMLifecycleState = .notConfigured
    fileprivate var activity = ActivityRing()
    var recentActivity: [BrokerActivity] { activity.chronological }
}

@MainActor @Observable
final class BrokerState {
    static let activityLimit = ActivityRing.capacity
    private nonisolated let storage: Mutex<BrokerSnapshot>
    private nonisolated let handshakeClients = Mutex<[String: UUID]>([:])
    private let store: PairingStore
    private var ledger: PairingLedger
    private var sessions: [UUID: SessionContext] = [:]

    init(role: BrokerRole, store: PairingStore) throws {
        self.store = store
        let ledger = try store.load()
        self.ledger = ledger
        storage = Mutex(BrokerSnapshot(isPaused: ledger.paused, pairedClients: ledger.pairedCount, role: role))
        publish(.started)
    }

    nonisolated func snapshot() -> BrokerSnapshot { storage.withLock { $0 } }

    var current: BrokerSnapshot {
        access(keyPath: \.current)
        return snapshot()
    }

    var isPaused: Bool { current.isPaused }
    var activeSessions: Int { current.activeSessions }
    var pairedClients: Int { current.pairedClients }
    var allowForegroundDefault: Bool { current.allowForegroundDefault }
    var role: BrokerRole { current.role }
    var sessionState: GUISessionState { current.sessionState }
    var permissions: PermissionSnapshot { current.permissions }
    var recentActivity: [BrokerActivity] { current.recentActivity }

    private func update(_ change: (inout BrokerSnapshot) -> Void) {
        withMutation(keyPath: \.current) { storage.withLock { change(&$0) } }
    }

    private func publish(_ event: BrokerEvent) {
        switch event {
        case .started, .paused, .resumed, .paired, .revoked, .revokedAll:
            handshakeClients.withLock { $0 = ledger.paused ? [:] : ledger.clients }
        default: break
        }
        update { snapshot in
            snapshot.isPaused = ledger.paused
            snapshot.activeSessions = sessions.count
            snapshot.pairedClients = ledger.pairedCount
            snapshot.activity.append(event)
        }
    }

    func report(_ report: SystemStatusReport, vmState: VMLifecycleState) {
        update {
            $0.permissions = report.permissions
            $0.sessionState = report.sessionState
            $0.vm = vmState
        }
    }

    func setPaused(_ paused: Bool) throws {
        var next = ledger
        next.paused = paused
        if paused { ledger = next; publish(.paused) }
        try store.save(next)
        if !paused { ledger = next; publish(.resumed) }
    }

    func approveClient() throws -> (id: UUID, token: String) {
        guard !ledger.paused else { throw Self.denied }
        guard ledger.clients.count < PairingStore.maximumClients else {
            throw MCLError(code: .busy, message: "Revoke unused clients before pairing another.")
        }
        let token = PairingStore.newToken(), id = UUID()
        var next = ledger
        next.clients[PairingStore.digest(token)] = id
        try store.save(next)
        ledger = next
        publish(.paired)
        return (id, token)
    }

    func revoke(_ id: UUID? = nil) throws {
        ledger.clients = ledger.clients.filter { id != nil && $0.value != id }
        if id == nil || ledger.guestHost?.id == id { ledger.guestHost?.revoked = true }
        sessions = sessions.filter { id != nil && $0.value.clientID != id?.uuidString }
        publish(id == nil ? .revokedAll : .revoked)
        do { try store.save(ledger) } catch {
            try? setPaused(true)
            throw error
        }
    }

    func connect(token: String, lane: LaneKind, laneID: String, surface: MCPSurface, allowForeground: Bool) throws -> UUID {
        guard !ledger.paused, token.utf8.count == 44,
              let client = ledger.clients[PairingStore.digest(token)] else { throw Self.denied }
        if snapshot().role == .guest, lane != .desktop || laneID != "desktop" { throw Self.denied }
        return try startSession(client: client, lane: lane, laneID: laneID, surface: surface, allowForeground: allowForeground)
    }

    nonisolated func authenticate(clientID: String, token: String) -> Bool {
        guard let id = UUID(uuidString: clientID), token.utf8.count == 44 else { return false }
        let digest = PairingStore.digest(token)
        return handshakeClients.withLock { $0[digest] == id }
    }

    fileprivate func connectVerifiedClient(_ id: UUID, lane: LaneKind, laneID: String, surface: MCPSurface) throws -> UUID {
        guard snapshot().role == .host, !ledger.paused, ledger.clients.values.contains(id) else { throw Self.denied }
        return try startSession(client: id, lane: lane, laneID: laneID, surface: surface, allowForeground: true)
    }

    fileprivate func connectVerifiedHost(_ publicKey: Data) throws -> UUID {
        guard !ledger.paused, snapshot().role == .guest, publicKey.count == 32 else { throw Self.denied }
        let digest = PairingStore.digest(publicKey.base64EncodedString())
        if ledger.guestHost?.digest != digest {
            var next = ledger
            next.guestHost = .init(digest: digest, id: UUID(), revoked: false)
            try store.save(next)
            if let previous = ledger.guestHost { sessions = sessions.filter { $0.value.clientID != previous.id.uuidString } }
            ledger = next
            publish(.paired)
        }
        guard let host = ledger.guestHost, !host.revoked else { throw Self.denied }
        return try startSession(client: host.id, lane: .desktop, laneID: "desktop", surface: .compact, allowForeground: false)
    }

    private func startSession(client: UUID, lane: LaneKind, laneID: String, surface: MCPSurface, allowForeground: Bool) throws -> UUID {
        guard sessions.count < 256 else { throw MCLError(code: .busy, message: "Session limit reached.") }
        let id = UUID()
        let context = SessionContext(clientID: client.uuidString, laneID: laneID, laneKind: lane,
                                     surface: surface, allowForeground: allowForeground && snapshot().allowForegroundDefault,
                                     generation: UInt64.random(in: 1...UInt64.max))
        sessions[id] = context
        publish(.connected)
        return id
    }

    func disconnect(_ session: UUID) {
        if sessions.removeValue(forKey: session) != nil { publish(.disconnected) }
    }

    func authorize(_ session: UUID, mutation: Bool) throws -> SessionContext {
        guard let context = sessions[session], !(mutation && ledger.paused) else {
            publish(.refused)
            throw Self.denied
        }
        return context
    }

    static var denied: MCLError { MCLError(code: .unauthorized, message: "Client or operation is not authorized.") }
}

@MainActor
final class BrokerRuntime {
    let state: BrokerState
    let directory: URL
    private let dependencies: BrokerDependencies
    private var refreshing = false

    init(directory: URL, role: BrokerRole, dependencies: BrokerDependencies) throws {
        self.directory = directory
        self.dependencies = dependencies
        state = try BrokerState(role: role, store: PairingStore(directory: directory))
    }

    func refreshStatus() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let report = await dependencies.observer.currentStatus()
        let vmState = state.snapshot().role == .host ? await dependencies.vm.listVMs().first?.state ?? report.vm.state : .notConfigured
        state.report(report, vmState: vmState)
    }

    func connect(token: String, lane: LaneKind = .desktop, laneID: String = "desktop", surface: MCPSurface = .compact,
                 allowForeground: Bool = true) throws -> BrokerConnection {
        let id = try state.connect(token: token, lane: lane, laneID: laneID, surface: surface, allowForeground: allowForeground)
        return BrokerConnection(id: id, runtime: self)
    }

    func acceptVerifiedGuestHost(publicKey: Data) throws -> BrokerConnection {
        try BrokerConnection(id: state.connectVerifiedHost(publicKey), runtime: self)
    }

    func acceptVerifiedClient(id: UUID, lane: LaneKind, laneID: String, surface: MCPSurface) throws -> BrokerConnection {
        try BrokerConnection(id: state.connectVerifiedClient(id, lane: lane, laneID: laneID, surface: surface), runtime: self)
    }

    fileprivate func list(_ session: UUID) async -> [MCPToolDefinition] {
        guard let context = try? state.authorize(session, mutation: false) else { return [] }
        let tools = await dependencies.toolExecutor.listTools(context: context)
        guard (try? state.authorize(session, mutation: false)) != nil else { return [] }
        return state.snapshot().role == .guest ? tools.filter { Self.guestTools.contains($0.name) } : tools
    }

    fileprivate func call(_ name: String, arguments: [String: JSONValue], session: UUID) async -> MCPCallResult {
        do {
            let context = try state.authorize(session, mutation: !Self.passiveTools.contains(name))
            if state.snapshot().role == .guest {
                guard Self.guestTools.contains(name), context.laneKind == .desktop, context.laneID == "desktop" else { throw BrokerState.denied }
                return await callGuest(name, arguments: arguments, context: context)
            }
            if name == "status", arguments.isEmpty, context.laneKind == .desktop {
                await refreshStatus()
                return Self.statusResult(state.snapshot())
            }
            return await dependencies.toolExecutor.callTool(name: name, arguments: arguments, context: context)
        } catch let error as MCLError { return .error(error) } catch { return .error(BrokerState.denied) }
    }

    private static let passiveTools: Set<String> = ["status", "observe", "verify_state", "wait_for_user"]
    private static let guestTools = passiveTools.union(["act", "manage"])

    private func callGuest(_ name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        switch name {
        case "status":
            await refreshStatus()
            return Self.statusResult(state.snapshot())
        case "act": return await dependencies.input.executeAct(arguments: arguments, context: context)
        case "manage": return await dependencies.input.executeManage(arguments: arguments, context: context)
        case "verify_state": return await dependencies.input.executeVerifyState(arguments: arguments, context: context)
        case "wait_for_user": return await dependencies.input.executeWaitForUser(arguments: arguments, context: context)
        case "observe":
            do {
                let request = try JSONDecoder().decode(ObservationRequest.self, from: JSONEncoder().encode(arguments))
                return try await dependencies.observer.observeWindow(windowHandle: request.window, surface: request.surface ?? "window",
                    sinceReceipt: request.since, find: request.find.map { FindQuery(text: $0.text, role: $0.role, withinRef: $0.within) },
                    includeImage: request.image != nil, crop: try request.image?.rect(), maxEdge: request.image?.maxEdge, context: context)
            } catch let error as MCLError { return .error(error) } catch {
                return .error(MCLError(code: .invalidRequest, message: "Invalid guest observation."))
            }
        default: return .error(BrokerState.denied)
        }
    }

    private struct ObservationRequest: Decodable {
        let window: String
        let surface, since: String?
        let find: Find?, image: Image?
        struct Find: Decodable { let text, role, within: String? }
        struct Image: Decodable {
            let crop: [Int]?, maxEdge: Int?
            func rect() throws -> RectValue? {
                guard let crop else { return nil }
                guard crop.count == 4, crop[0] >= 0, crop[1] >= 0, crop[2] > 0, crop[3] > 0 else {
                    throw MCLError(code: .invalidRequest, message: "Invalid window crop.")
                }
                return RectValue(x: Double(crop[0]), y: Double(crop[1]), width: Double(crop[2]), height: Double(crop[3]))
            }
        }
    }

    static func statusResult(_ snapshot: BrokerSnapshot) -> MCPCallResult {
        let report = SystemStatusReport(sessionState: snapshot.sessionState, permissions: snapshot.permissions,
            allowForegroundDefault: snapshot.allowForegroundDefault, vm: VMStatusSnapshot(state: snapshot.vm), activeSessions: snapshot.activeSessions)
        let structured = try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(report))
        return .text("\(snapshot.role.rawValue) · \(snapshot.sessionState.rawValue)", structured: structured)
    }
}

struct BrokerConnection: MCPToolExecutorProtocol {
    fileprivate let id: UUID
    fileprivate let runtime: BrokerRuntime
    func close() async { await runtime.state.disconnect(id) }
    func listTools(context: SessionContext) async -> [MCPToolDefinition] { await runtime.list(id) }
    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        await runtime.call(name, arguments: arguments, session: id)
    }
}
