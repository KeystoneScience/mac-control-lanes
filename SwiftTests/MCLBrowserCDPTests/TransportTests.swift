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
    func send(_ data: Data) async throws {
        writes.append(try JSONDecoder().decode(URLSessionCDPTransport.Packet.self, from: data)); await count.increment()
    }
    func receive() async throws -> Data { try await frames.receive() }
    func ping(_ reply: @escaping @Sendable (Bool) -> Void) { Task { await pings.increment() } }
    func cancel() { Task { await frames.finish() } }
    func put(_ packet: URLSessionCDPTransport.Packet) async throws { await frames.put(try JSONEncoder().encode(packet)) }
}

@Suite struct TransportTests {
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
        await wire.count.wait(for: 2); await timers.rpc.wait(for: 2); await timers.fire(.seconds(15))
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
