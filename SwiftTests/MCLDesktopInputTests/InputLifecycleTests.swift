import Foundation
import MCLContracts
import Synchronization
import Testing

@testable import MCLDesktopInput

extension MCLDesktopInputTests {
    private func key(_ id: String) -> RequestLedger.Key { .init(clientID: "owner", requestID: id) }
    private func receipt(_ id: String, _ outcome: ActionOutcome = .verifiedEffect) -> ActionBatchReceipt {
        .init(requestID: id, targetHandle: "window", baseReceipt: "base", overallOutcome: outcome, steps: [])
    }

    @Test func ledgerEvictsCompletedFromMemoryWithoutAllowingReplayWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("journal.json")
        let ledger = try RequestLedger(journal: path, completedLimit: 3)
        let ambiguous = receipt("uncertain", .dispatchedUnverified)
        _ = try await ledger.admit(key("pending"), digest: "original")
        try await ledger.markPossible(key("pending"), pending: receipt("pending", .dispatchedUnverified))
        for index in 0..<10 {
            let id = index == 0 ? "uncertain" : String(index)
            _ = try await ledger.admit(key(id), digest: "original")
            try await ledger.finish(key(id), receipt: index == 0 ? ambiguous : receipt(id))
        }
        #expect(await ledger.residentCompletedCount == 3)
        let mainRecords = try JSONDecoder().decode(
            [RequestLedger.Key: RequestLedger.Entry].self, from: Data(contentsOf: path))
        #expect(mainRecords.count == 4 && mainRecords[key("pending")] != nil && mainRecords[key("uncertain")] == nil)
        let recovered = try RequestLedger(journal: path, completedLimit: 1)
        #expect(await recovered.residentCompletedCount == 1)
        for (id, expected) in [
            ("pending", receipt("pending", .dispatchedUnverified)), ("uncertain", ambiguous), ("2", receipt("2")),
            ("9", receipt("9")),
        ] {
            guard case .replay(let saved) = try await recovered.admit(key(id), digest: "original") else {
                Issue.record("Readmitted a previous request")
                continue
            }
            #expect(saved == expected)
            await #expect(throws: MCLError.self) { try await recovered.admit(key(id), digest: "changed") }
        }
        #expect(await recovered.residentCompletedCount == 1)
    }

    @Test func inMemoryLedgerEvictionAndDuplicateCancellationLeaveOwnerIntact() async throws {
        let ledger = RequestLedger(completedLimit: 1)
        for id in ["café", "second"] {
            _ = try await ledger.admit(key(id), digest: "exact")
            try await ledger.finish(key(id), receipt: receipt(id))
        }
        guard case .replay(let saved) = try await ledger.admit(key("cafe\u{301}"), digest: "exact") else {
            Issue.record("Cold request became fresh")
            return
        }
        #expect(saved == receipt("café"))
        #expect(await ledger.residentCompletedCount == 1)
        let held = key("held")
        _ = try await ledger.admit(held, digest: "same")
        try await ledger.markPossible(held)
        let duplicate = Task { try await ledger.admit(held, digest: "same") }
        await Task.yield()
        duplicate.cancel()
        await #expect(throws: CancellationError.self) { try await duplicate.value }
        try await ledger.finish(held, receipt: receipt("held"))
        guard case .replay = try await ledger.admit(held, digest: "same") else {
            Issue.record("Lost owner result")
            return
        }
    }

    @Test func grantExpirySingleUseAndReleasedFence() async throws {
        let fixture = Fixture()
        let context = fixture.context()
        let target = fixture.driver.target
        let epoch = ContinuousClock.now
        let ticks = Mutex(0)
        let manager = ForegroundLeaseManager(
            probe: { ActivitySample(idle: 12, lastHardwareInput: 10) },
            now: { epoch + .seconds(ticks.withLock { $0 }) })
        let grant = try await manager.issueGrant(
            context: context, target: target, intentDigest: "edit", lifetime: .seconds(2))
        await #expect(throws: MCLError.self) {
            try await manager.acquire(target, context: context, exclusive: true, digest: "other", token: grant)
        }
        let held = try await manager.acquire(target, context: context, exclusive: true, digest: "edit", token: grant)
        try held.fence.check()
        ticks.withLock { $0 = 2 }
        #expect(throws: MCLError.self) { try held.fence.check() }
        await manager.release(held)
        ticks.withLock { $0 = 1 }
        #expect(throws: MCLError.self) { try held.fence.check() }
        await #expect(throws: MCLError.self) {
            try await manager.acquire(target, context: context, exclusive: true, digest: "edit", token: grant)
        }
        let next = try await manager.acquire(target, context: context, exclusive: false, digest: "edit", token: nil)
        await manager.release(held)
        try next.fence.check()
        await manager.release(next)
        #expect(throws: MCLError.self) { try next.fence.check() }
    }

    @Test func implicitLeaseWaitsForBriefHumanActivityAndKeepsFence() async throws {
        let time = MockTime()
        let manager = ForegroundLeaseManager(
            allowImplicitForeground: true,
            probe: { time.sample },
            sleep: { _ in
                time.advance(0.1)
                if time.now >= 1000.4 { time.human() }
                await Task.yield()
            })
        time.advance(-19.8)
        let context = SessionContext(clientID: "owner", laneID: "desktop", laneKind: .desktop)
        let target = InputTarget(handle: "window", generation: 1, process: .init(pid: 5, startTimeMicros: 1, bundleID: "com.example.App"), windowID: 9)
        let lease = try await manager.acquire(target, context: context, exclusive: true, digest: "edit", token: nil)
        try lease.fence.check()
        await manager.release(lease)
        let disallowed = SessionContext(
            clientID: context.clientID,
            laneID: context.laneID,
            laneKind: context.laneKind,
            surface: context.surface,
            allowForeground: false,
            allowClipboard: context.allowClipboard,
            generation: context.generation)
        await #expect(throws: MCLError.self) {
            try await manager.acquire(target, context: disallowed, exclusive: true, digest: "edit", token: nil)
        }
    }

    @Test func shortestVerifyDeadlineAllowsTwoSeparatedSamples() async {
        let fixture = Fixture()
        let time = fixture.time
        fixture.driver.samples = [.satisfied("same"), .satisfied("same")]
        fixture.driver.afterSample = { time.advance(0.005) }
        let result = await fixture.service.executeVerifyState(
            arguments: [
                "window": .string("win"),
                "expect": .object(["windowExists": .bool(true)]), "timeoutMs": .int(100),
            ], context: fixture.context())
        #expect(result.structuredContent?["state"] == .string("satisfied") && fixture.driver.sampled == 2)
        #expect(time.now > 1000.05 && time.now < 1000.1)
    }

    @Test func expiredOrCancelledWaitNeverClaimsCompletion() async {
        let fixture = Fixture()
        let time = fixture.time
        let stopping = InputClock(
            now: { time.now }, activity: { time.sample },
            sleep: { seconds in
                time.advance(seconds)
                withUnsafeCurrentTask { $0?.cancel() }
            })
        let service = DesktopInputService(
            driver: fixture.driver, router: MockRouter(), ledger: RequestLedger(), leases: fixture.leases,
            clock: stopping)
        let result = await Task {
            await service.executeWaitForUser(arguments: ["timeoutSec": .int(1)], context: fixture.context())
        }.value
        #expect(result.structuredContent?["error"] == .string("cancelled"))
        #expect(result.structuredContent?["resume"] == nil && fixture.driver.wrote.isEmpty)
    }

    @Test func ledgerPersistsAtomicallyInSameDirectoryWith0600Permissions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("journal.json")
        let ledger = try RequestLedger(journal: path, completedLimit: 4)
        _ = try await ledger.admit(key("sandboxed"), digest: "digest")
        try await ledger.finish(key("sandboxed"), receipt: receipt("sandboxed"))
        let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(entries == ["journal.json"])
    }

    @MainActor @Test func closeWitnessToleratesMidTeardownAXInvalidationUntilWindowServerDropsID() throws {
        // Window still open with live AX handle -> keep polling.
        #expect(try LiveMacOSInputDriver.closeWitnessSettled(
            matchPIDs: [42], expectedPID: 42, processStillMatches: true, currentAXWindowID: 99, expectedWindowID: 99) == false)
        // AppKit invalidated AXUIElement while WindowServer still holds the closing CGWindowID -> keep polling.
        #expect(try LiveMacOSInputDriver.closeWitnessSettled(
            matchPIDs: [42], expectedPID: 42, processStillMatches: true, currentAXWindowID: nil, expectedWindowID: 99) == false)
        // WindowServer dropped the CGWindowID -> close verified!
        #expect(try LiveMacOSInputDriver.closeWitnessSettled(
            matchPIDs: [], expectedPID: 42, processStillMatches: true, currentAXWindowID: nil, expectedWindowID: 99) == true)
        // Recycled window ID owned by another PID or mismatched process -> fail closed with staleRef.
        #expect(throws: MCLError.self) {
            try LiveMacOSInputDriver.closeWitnessSettled(
                matchPIDs: [77], expectedPID: 42, processStillMatches: true, currentAXWindowID: nil, expectedWindowID: 99)
        }
        #expect(throws: MCLError.self) {
            try LiveMacOSInputDriver.closeWitnessSettled(
                matchPIDs: [42], expectedPID: 42, processStillMatches: false, currentAXWindowID: nil, expectedWindowID: 99)
        }
        #expect(throws: MCLError.self) {
            try LiveMacOSInputDriver.closeWitnessSettled(
                matchPIDs: [42], expectedPID: 42, processStillMatches: true, currentAXWindowID: 100, expectedWindowID: 99)
        }
    }
}
