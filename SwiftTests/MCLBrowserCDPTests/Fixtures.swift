import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

struct WireCall: Equatable, Sendable {
    let method: String
    let params: CDPFields
    let session: String?
}

func target(_ id: String, url: String = "https://example.test/", type: String = "page", context: String? = "ctx", opener: String? = nil) -> CDPTargetInfo {
    CDPTargetInfo(targetID: id, type: type, url: url, browserContextID: context, openerID: opener)
}

func fields(_ info: CDPTargetInfo) -> JSONValue {
    var value: CDPFields = ["targetId": .string(info.targetID), "url": .string(info.url), "type": .string(info.type)]
    value["browserContextId"] = info.browserContextID.map(JSONValue.string)
    value["openerId"] = info.openerID.map(JSONValue.string)
    return .object(value)
}

actor FakeCDP: CDPTransportProtocol {
    nonisolated let events: AsyncStream<CDPEvent>
    private let sink: AsyncStream<CDPEvent>.Continuation
    private(set) var calls: [WireCall] = []
    private var inventory: [String: CDPTargetInfo] = [:]
    private var replies: [String: Result<CDPFields, MCLError>] = [:]
    private var pause: (method: String, entered: Counter, resume: Counter)?
    init() { (events, sink) = AsyncStream.makeStream() }

    func publish(_ info: CDPTargetInfo) { inventory[info.targetID] = info }
    func emit(_ event: CDPEvent) { sink.yield(event) }
    func reply(_ method: String, _ result: Result<CDPFields, MCLError>) { replies[method] = result }
    func pauseNext(_ method: String, entered: Counter, resume: Counter) { pause = (method, entered, resume) }
    func send(_ method: String, params: CDPFields, sessionId: String?) async throws -> CDPFields {
        calls.append(WireCall(method: method, params: params, session: sessionId))
        if let gate = pause, gate.method == method { pause = nil; await gate.entered.increment(); await gate.resume.wait(for: 1) }
        if let reply = replies[method] { return try reply.get() }
        let id = params["targetId"]?.stringValue ?? sessionId.map { String($0.dropFirst(2)) } ?? ""
        switch method {
        case "Target.getTargetInfo": return inventory[id].map { ["targetInfo": fields($0)] } ?? [:]
        case "Target.attachToTarget": return ["sessionId": .string("s:" + id)]
        case "Target.closeTarget":
            if id == "unknown" { throw fault(.outcomeUnknown, "Fake disconnect") }
            return ["success": .bool(id != "failed")]
        case "Target.getTargets": return ["targetInfos": .array(inventory.values.map(fields))]
        default: return [:]
        }
    }
    func shutdown() { sink.finish() }
}

final class Scratch: Sendable {
    let root: URL
    init(in parent: URL = FileManager.default.temporaryDirectory) throws {
        guard let canonical = realpath(parent.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(canonical) }
        root = URL(fileURLWithPath: String(cString: canonical)).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    func write(_ name: String, _ text: String, mode: Int = 0o600) throws {
        let file = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }
    func discovery(_ generation: String = "one") throws -> ChromeDiscovery {
        try write("Local State", #"{"profile":{"info_cache":{"Default":{},"Profile 1":{}}}}"#)
        try write("DevToolsActivePort", "32101\n/devtools/browser/\(generation)\n")
        return try ChromeDiscovery(userDataRoot: root)
    }
    deinit { try? FileManager.default.removeItem(at: root) }
}

func expectCode(_ code: MCLErrorCode, _ operation: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async {
    do { try await operation(); Issue.record("Expected \(code.rawValue)", sourceLocation: sourceLocation) }
    catch let error as MCLError { #expect(error.code == code, sourceLocation: sourceLocation) }
    catch { Issue.record("Unexpected failure: \(type(of: error))", sourceLocation: sourceLocation) }
}

actor Counter {
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    func increment() {
        count += 1
        let ready = waiters.filter { $0.0 <= count }; waiters.removeAll { $0.0 <= count }
        for (_, waiter) in ready { waiter.resume() }
    }
    func wait(for value: Int) async {
        if count < value { await withCheckedContinuation { waiters.append((value, $0)) } }
    }
    var total: Int { count }
}

actor TestTimers {
    let callers = Counter(), handshakes = Counter(), rpc = Counter()
    private var pending: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    func sleep(_ delay: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = (delay, continuation)
                let counter = delay == .seconds(25) ? callers : delay == .seconds(300) ? handshakes : rpc
                Task { await counter.increment() }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { pending.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
    func fire(_ duration: Duration) {
        for (id, _) in pending.filter({ $0.value.0 == duration }) { pending.removeValue(forKey: id)?.1.resume() }
    }
}

actor Handshakes {
    let starts = Counter()
    private var pending: [CheckedContinuation<any CDPTransportProtocol, any Error>] = []
    func connect(_ endpoint: ChromeEndpoint) async throws -> any CDPTransportProtocol {
        try await withCheckedThrowingContinuation { continuation in
            pending.append(continuation); Task { await starts.increment() }
        }
    }
    func complete(_ result: Result<any CDPTransportProtocol, any Error>) { pending.removeFirst().resume(with: result) }
}

final class LockedList<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []
    func append(_ value: Element) { lock.withLock { storage.append(value) } }
    var values: [Element] { lock.withLock { storage } }
}

final class FakeWorker: WorkerProcess, @unchecked Sendable {
    let processID: Int32 = 4321
    private let lock = NSLock(), sink: AsyncStream<Void>.Continuation, events: AsyncStream<Void>
    private var active = true
    private let ready: @Sendable () async throws -> URL
    init(ready: @escaping @Sendable () async throws -> URL = { URL(string: "ws://127.0.0.1:32101/devtools/browser/one")! }) {
        (events, sink) = AsyncStream.makeStream(); self.ready = ready
    }
    var isRunning: Bool { lock.withLock { active } }
    func listeningEndpoint() async throws -> URL { try await ready() }
    func terminate() { lock.withLock { active = false }; sink.finish() }
    func waitForExit() async { for await _ in events {} }
}
