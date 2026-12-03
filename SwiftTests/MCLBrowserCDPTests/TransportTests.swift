import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

private actor FrameQueue {
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data, any Error>?
    private var ended = false
    func receive() async throws -> Data {
        if !queue.isEmpty { return queue.removeFirst() }
        if ended { throw CancellationError() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func put(_ data: Data) {
        if let waiter { self.waiter = nil; waiter.resume(returning: data) } else { queue.append(data) }
    }
    func finish() { ended = true; waiter?.resume(throwing: CancellationError()); waiter = nil }
}

private final class MemoryWire: CDPWire {
    let writes = LockedList<URLSessionCDPTransport.Packet>(), count = Counter(), pings = Counter()
    let frames = FrameQueue()
    let replies = LockedList<@Sendable (Bool) -> Void>()
    private let afterWrite: @Sendable (String?) async throws -> Void
    init(afterWrite: @escaping @Sendable (String?) async throws -> Void = { _ in }) { self.afterWrite = afterWrite }
    func send(_ data: Data) async throws {
        let packet = try JSONDecoder().decode(URLSessionCDPTransport.Packet.self, from: data)
        writes.append(packet); await count.increment(); try await afterWrite(packet.method)
    }
    func receive() async throws -> Data { try await frames.receive() }
    func ping(_ reply: @escaping @Sendable (Bool) -> Void) { replies.append(reply); Task { await pings.increment() } }
    func cancel() { Task { await frames.finish() } }
    func put(_ packet: URLSessionCDPTransport.Packet) async throws { await frames.put(try JSONEncoder().encode(packet)) }
}

@Suite struct TransportTests {
    @Test func productionSocketAndDecoderAcceptMultiMiBMessages() async throws {
        let temp = try Scratch(), socket = WebSocketWire(endpoint: try temp.discovery().endpoint)
        #expect(socket.socket.state == .suspended)
        #expect(socket.socket.maximumMessageSize == 16 * 1024 * 1024)
        socket.cancel()
        let wire = MemoryWire(), transport = URLSessionCDPTransport(wire: wire)
        let request = Task { try await transport.send("Page.captureScreenshot", sessionId: "page") }
        await wire.count.wait(for: 1)
        let size = 9 * 1024 * 1024
        try await wire.put(.init(id: wire.writes.values.first?.id, sessionId: "page", result: ["data": .string(String(repeating: "A", count: size))]))
        #expect(try await request.value["data"]?.stringValue?.utf8.count == size)
        await transport.shutdown()
    }

    @Test func disconnectDrainsAllWaitersAndIgnoresLateTimeoutPongAndShutdown() async throws {
        let wire = MemoryWire(), timers = TestTimers(), transport = URLSessionCDPTransport(wire: wire, sleep: timers.sleep)
        let requests = (0..<12).map { number in Task { try await transport.send("Read", sessionId: "page-\(number)") } }
        await wire.count.wait(for: 12); await timers.rpc.wait(for: 12)
        await transport.startHeartbeat(); await timers.callers.wait(for: 1); await timers.fire(.seconds(25)); await wire.pings.wait(for: 1)
        await wire.frames.finish()
        for request in requests { await expectCode(.outcomeUnknown) { _ = try await request.value }; request.cancel() }
        await transport.shutdown(); wire.replies.values.first?(false); await timers.fire(.seconds(60)); await timers.fire(.seconds(25))
        await expectCode(.brokerUnavailable) { _ = try await transport.send("Next") }
        var events = transport.events.makeAsyncIterator()
        #expect(await events.next() == nil)
        #expect(wire.writes.values.count == 12 && wire.replies.values.count == 1)
    }

    @Test func cancelledWriterCannotPoisonAnUnrelatedPendingRequest() async throws {
        let failed = Counter()
        let wire = MemoryWire { method in
            if method == "Cancelled" {
                do { try await Task.sleep(for: .seconds(60)) } catch { await failed.increment(); throw error }
            }
        }
        let transport = URLSessionCDPTransport(wire: wire)
        let cancelled = Task { try await transport.send("Cancelled") }
        await wire.count.wait(for: 1)
        let live = Task { try await transport.send("Survivor") }; await wire.count.wait(for: 2)
        cancelled.cancel(); await expectCode(.outcomeUnknown) { _ = try await cancelled.value }
        await failed.wait(for: 1)
        let survivor = try #require(wire.writes.values.first { $0.method == "Survivor" }?.id)
        try await wire.put(.init(id: survivor, result: ["ok": .bool(true)]))
        #expect(try await live.value == ["ok": .bool(true)])
        await transport.shutdown()
    }

    @Test func multiplexesOutOfOrderRepliesAndEvents() async throws {
        let wire = MemoryWire(), transport = URLSessionCDPTransport(wire: wire)
        let first = Task { try await transport.send("First", sessionId: "A") }
        await wire.count.wait(for: 1)
        let second = Task { try await transport.send("Second", sessionId: "B") }
        await wire.count.wait(for: 2)
        let requests = wire.writes.values
        let a = try #require(requests[0].id), b = try #require(requests[1].id)
        #expect(a != b)
        try await wire.put(.init(id: b, sessionId: "B", result: ["received": .string("B")]))
        try await wire.put(.init(method: "Page.loadEventFired", sessionId: "A"))
        try await wire.put(.init(id: a, sessionId: "A", result: ["received": .string("A")]))
        #expect(try await first.value == ["received": .string("A")])
        #expect(try await second.value == ["received": .string("B")])
        var iterator = transport.events.makeAsyncIterator()
        #expect(await iterator.next() == CDPEvent("Page.loadEventFired", sessionId: "A"))
        await transport.shutdown(); #expect(await iterator.next() == nil)
    }

    @Test func cancellationAndTimeoutDoNotReplayOrStealReplies() async throws {
        let wire = MemoryWire(), timers = TestTimers(), transport = URLSessionCDPTransport(wire: wire, sleep: timers.sleep)
        let cancelled = Task { try await transport.send("Mutate") }
        await wire.count.wait(for: 1); await timers.rpc.wait(for: 1); cancelled.cancel()
        await expectCode(.outcomeUnknown) { _ = try await cancelled.value }
        let late = try #require(wire.writes.values.first?.id)
        try await wire.put(.init(id: late, result: ["late": .bool(true)]))
        let timed = Task { try await transport.send("Second") }
        await wire.count.wait(for: 2); await timers.rpc.wait(for: 2); await timers.fire(.seconds(60))
        await expectCode(.outcomeUnknown) { _ = try await timed.value }
        #expect(wire.writes.values.map(\.method) == ["Mutate", "Second"])
        await transport.shutdown()
    }

    @Test func oversizedFramesMismatchedSessionAndDroppedEventsFailClosed() async throws {
        for scenario in ["oversize", "crossed", "events"] {
            let wire = MemoryWire(), transport = URLSessionCDPTransport(wire: wire, frameLimit: 256, eventLimit: 1)
            await expectCode(.invalidRequest) { _ = try await transport.send(String(repeating: "x", count: 257)) }
            let pending = Task { try await transport.send("Read", sessionId: "page") }
            await wire.count.wait(for: 1)
            switch scenario {
            case "oversize": await wire.frames.put(Data(repeating: 0, count: 257))
            case "crossed": try await wire.put(.init(id: wire.writes.values.first?.id, sessionId: "other", result: [:]))
            default:
                try await wire.put(.init(method: "First")); try await wire.put(.init(method: "Overflow"))
            }
            await expectCode(.outcomeUnknown) { _ = try await pending.value }
            await expectCode(scenario == "oversize" ? .invalidRequest : .securityUnverified) { _ = try await transport.send("Next") }
            #expect(wire.writes.values.count == 1)
        }
    }

    @Test func missingPongTerminatesPendingRequest() async throws {
        let wire = MemoryWire(), timers = TestTimers(), transport = URLSessionCDPTransport(wire: wire, sleep: timers.sleep)
        let pending = Task { try await transport.send("Read") }
        await wire.count.wait(for: 1)
        await transport.startHeartbeat()
        await timers.callers.wait(for: 1); await timers.fire(.seconds(25)); await wire.pings.wait(for: 1)
        await timers.callers.wait(for: 2); await timers.fire(.seconds(25))
        await expectCode(.outcomeUnknown) { _ = try await pending.value }
        await expectCode(.brokerUnavailable) { _ = try await transport.send("Next") }
    }
}
