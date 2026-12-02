import Foundation
import MCLContracts

public typealias CDPFields = [String: JSONValue]

public struct CDPEvent: Codable, Sendable, Equatable {
    public let method: String
    public let params: CDPFields
    public let sessionId: String?

    public init(_ method: String, _ params: CDPFields = [:], sessionId: String? = nil) {
        self.method = method
        self.params = params
        self.sessionId = sessionId
    }
}

public protocol CDPTransportProtocol: AnyObject, Sendable {
    var events: AsyncStream<CDPEvent> { get }
    func send(_ method: String, params: CDPFields, sessionId: String?) async throws -> CDPFields
    func shutdown() async
}

func fault(_ code: MCLErrorCode, _ message: String) -> MCLError {
    MCLError(code: code, message: message)
}

typealias CDPSleep = @Sendable (Duration) async throws -> Void

protocol CDPWire: Sendable {
    func send(_ data: Data) async throws
    func receive() async throws -> Data
    func ping(_ reply: @escaping @Sendable (Bool) -> Void)
    func cancel()
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class WebSocketWire: CDPWire {
    let socket: URLSessionWebSocketTask
    let session: URLSession

    init(endpoint: ChromeEndpoint) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false,
                                            "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false]
        config.timeoutIntervalForRequest = 310
        self.session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        self.socket = session.webSocketTask(with: endpoint.webSocketURL)
        socket.maximumMessageSize = URLSessionCDPTransport.maximumMessageSize
    }

    func send(_ data: Data) async throws {
        do { try await socket.send(.string(String(decoding: data, as: UTF8.self))) }
        catch { throw failure() }
    }

    func receive() async throws -> Data {
        do {
            switch try await socket.receive() {
            case .data(let data): return data
            case .string(let text): return Data(text.utf8)
            @unknown default: throw fault(.invalidRequest, "Unknown WebSocket frame")
            }
        } catch { throw failure() }
    }

    private func failure() -> MCLError {
        if socket.closeCode == .messageTooBig { return fault(.invalidRequest, "Oversized CDP message") }
        if (socket.response as? HTTPURLResponse)?.statusCode == 403 {
            return fault(.permissionDenied, "Chrome declined the connection")
        }
        return fault(.brokerUnavailable, "Chrome connection lost")
    }

    func ping(_ reply: @escaping @Sendable (Bool) -> Void) { socket.sendPing { reply($0 == nil) } }
    func cancel() { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
}

public actor URLSessionCDPTransport: CDPTransportProtocol {
    static let maximumMessageSize = 16 * 1024 * 1024
    struct Packet: Codable {
        var id: Int?
        var method: String?
        var params: CDPFields?
        var sessionId: String?
        var result: CDPFields?
        var error: CDPFields?
    }

    private struct Pending {
        let session: String?
        let continuation: CheckedContinuation<CDPFields, any Error>
        let timer: Task<Void, Never>
        let writer: Task<Void, Never>
    }

    public nonisolated let events: AsyncStream<CDPEvent>
    private let sink: AsyncStream<CDPEvent>.Continuation
    private let wire: any CDPWire
    private let frameLimit: Int
    private let sleep: CDPSleep
    private var reader: Task<Void, Never>?
    private var heart: Task<Void, Never>?
    private var awaitingPong = false
    private var nextID = 0
    private var pending: [Int: Pending] = [:]
    private var terminal: MCLError?

    init(wire: any CDPWire, frameLimit: Int = URLSessionCDPTransport.maximumMessageSize, eventLimit: Int = 512,
         sleep: @escaping CDPSleep = { try await Task.sleep(for: $0) }) {
        self.wire = wire
        self.frameLimit = frameLimit
        self.sleep = sleep
        (events, sink) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(eventLimit))
    }

    static func connect(_ endpoint: ChromeEndpoint) async throws -> any CDPTransportProtocol {
        try Task.checkCancellation()
        let wire = WebSocketWire(endpoint: endpoint)
        let transport = URLSessionCDPTransport(wire: wire)
        wire.socket.resume()
        do {
            let version = try await transport.request("Browser.getVersion", [:], nil, timeout: .seconds(300))
            guard let product = version["product"]?.stringValue,
                  product.hasPrefix("Chrome/") || product.hasPrefix("HeadlessChrome/") || product.hasPrefix("Chromium/"),
                  version["protocolVersion"]?.stringValue?.isEmpty == false else {
                throw fault(.securityUnverified, "Endpoint did not identify a Chrome CDP browser")
            }
            await transport.startHeartbeat()
            return transport
        } catch { await transport.shutdown(); throw error }
    }

    func startHeartbeat() {
        guard heart == nil, terminal == nil else { return }
        heart = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(.seconds(25)) } catch { return }
                guard let self else { return }
                await self.pulse()
            }
        }
    }

    private func pulse() {
        guard !awaitingPong else { finish(fault(.brokerUnavailable, "Chrome heartbeat expired")); return }
        guard terminal == nil else { return }
        awaitingPong = true
        wire.ping { [weak self] success in Task { await self?.pong(success) } }
    }

    private func pong(_ success: Bool) {
        awaitingPong = false
        if !success { finish(fault(.brokerUnavailable, "Chrome heartbeat failed")) }
    }

    private func startReader() {
        guard reader == nil else { return }
        reader = Task { [weak self, wire] in
            do {
                while !Task.isCancelled {
                    let frame = try await wire.receive()
                    guard let self else { return }
                    guard await self.receiveFrame(frame) else { return }
                }
            } catch { await self?.connectionFailed(error) }
        }
    }

    public func send(_ method: String, params: CDPFields = [:], sessionId: String? = nil) async throws -> CDPFields {
        try await request(method, params, sessionId, timeout: .seconds(15))
    }

    func request(_ method: String, _ params: CDPFields, _ session: String?, timeout: Duration) async throws -> CDPFields {
        if let terminal { throw terminal }
        try Task.checkCancellation()
        guard pending.count < 256, nextID < Int.max else { throw fault(.busy, "Too many CDP requests") }
        nextID += 1
        let id = nextID
        let data = try JSONEncoder().encode(Packet(id: id, method: method, params: params, sessionId: session))
        guard data.count <= frameLimit else { throw fault(.invalidRequest, "CDP request is too large") }
        startReader()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let terminal { continuation.resume(throwing: terminal); return }
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                let timer = Task { [weak self, sleep] in
                    do { try await sleep(timeout) } catch { return }
                    await self?.expire(id, reason: "CDP request timed out after dispatch")
                }
                let writer = Task { [weak self, wire] in
                    guard !Task.isCancelled else { return }
                    do { try await wire.send(data) } catch { await self?.writeFailed(id, error) }
                }
                pending[id] = Pending(session: session, continuation: continuation, timer: timer, writer: writer)
            }
        } onCancel: { Task { await self.expire(id, reason: "CDP request cancelled after dispatch") } }
    }

    private func receiveFrame(_ data: Data) -> Bool {
        guard terminal == nil else { return false }
        do { try accept(data); return true } catch { connectionFailed(error); return false }
    }

    private func accept(_ data: Data) throws {
        guard data.count <= frameLimit else { throw fault(.invalidRequest, "Oversized CDP frame") }
        let packet = try JSONDecoder().decode(Packet.self, from: data)
        if let id = packet.id {
            guard let item = pending[id] else { return }
            guard item.session == packet.sessionId, (packet.result == nil) != (packet.error == nil) else {
                throw fault(.securityUnverified, "Invalid CDP reply envelope")
            }
            if let result = packet.result { complete(id, .success(result)) }
            else { complete(id, .failure(fault(.invalidRequest, "Chrome rejected the command"))) }
        } else {
            guard let method = packet.method else { throw fault(.invalidRequest, "Invalid CDP event") }
            switch sink.yield(CDPEvent(method, packet.params ?? [:], sessionId: packet.sessionId)) {
            case .enqueued: break
            default: throw fault(.securityUnverified, "CDP event continuity lost")
            }
        }
    }

    private func complete(_ id: Int, _ result: Result<CDPFields, any Error>) {
        guard let item = pending.removeValue(forKey: id) else { return }
        item.timer.cancel(); item.writer.cancel(); item.continuation.resume(with: result)
    }

    private func expire(_ id: Int, reason: String) { complete(id, .failure(fault(.outcomeUnknown, reason))) }
    private func writeFailed(_ id: Int, _ error: any Error) {
        if pending[id] != nil { connectionFailed(error) }
    }
    private func connectionFailed(_ error: any Error) {
        finish(error as? MCLError ?? fault(.brokerUnavailable, "CDP stream ended"))
    }
    private func finish(_ error: MCLError) {
        guard terminal == nil else { return }
        terminal = error
        reader?.cancel(); heart?.cancel(); wire.cancel(); sink.finish()
        let unresolved = error.code == .permissionDenied ? error : fault(.outcomeUnknown, "Connection ended during CDP request")
        for id in Array(pending.keys) { complete(id, .failure(unresolved)) }
    }
    public func shutdown() { finish(fault(.brokerUnavailable, "CDP transport closed")) }
    deinit { reader?.cancel(); heart?.cancel(); wire.cancel(); sink.finish() }
}
