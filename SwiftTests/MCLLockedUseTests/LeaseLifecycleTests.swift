import Foundation
import MCLContracts
import MCLLockedUse
import Testing

final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}

func testNonce(_ value: Int) -> String { String(format: "%032x", value) }

private let leaseNonce = String(repeating: "c", count: 32)
private let epochNow: Int64 = 1_700_000_000_000

private func makeMachine(
    _ clock: ManualClock, installed: Bool = true, enabled: Bool = true, brokerPaused: Bool = false
) -> LeaseStateMachine {
    LeaseStateMachine(
        configuration: .init(installed: installed, enabled: enabled, brokerPaused: brokerPaused),
        maximumTurnDuration: .seconds(20),
        now: { clock.now }, epochMilliseconds: { epochNow }, makeNonce: { leaseNonce }
    )
}

/// Drives a machine to `.armed` for `leaseID`.
private func arm(_ machine: inout LeaseStateMachine, _ clock: ManualClock, leaseID: String = "lease-1", ttl: Int = 30) {
    #expect(machine.handle(.beginArm(leaseID: leaseID, ttlSeconds: ttl, now: clock.now)) == [.armGuardian(leaseID: leaseID)])
    #expect(machine.handle(.guardianReady(leaseID: leaseID, displayCount: 2, now: clock.now)) == [.wakeDisplay])
}

private func decision(_ effects: [LeaseStateMachine.Effect]) -> UnlockDecisionResponse? {
    for case let .unlockDecision(response) in effects { return response }
    return nil
}

@Suite struct LeaseLifecycleTests {
    @Test func defaultOffRefusesArmingAndUnlocking() {
        let clock = ManualClock()
        var machine = LeaseStateMachine(now: { clock.now })
        #expect(machine.configuration == .init(installed: false, enabled: false, brokerPaused: false))
        #expect(machine.handle(.beginArm(leaseID: "a", ttlSeconds: 10, now: clock.now)) == [.refused(reason: "locked use is not installed")])
        #expect(decision(machine.handle(.pluginUnlockCheck(requestNonce: testNonce(1), now: clock.now)))?.allow == false)
        for (installed, enabled, paused, reason) in [
            (true, false, false, "locked use is disabled"), (true, true, true, "broker is paused"),
        ] {
            var gated = makeMachine(clock, installed: installed, enabled: enabled, brokerPaused: paused)
            #expect(gated.handle(.beginArm(leaseID: "a", ttlSeconds: 10, now: clock.now)) == [.refused(reason: reason)])
            #expect(gated.state == .idle)
        }
        var restoredPaused = LeaseStateMachine(
            configuration: .init(installed: true, enabled: true), pausedUntilManualUnlock: true, lastRelockReason: "input",
            now: { clock.now }
        )
        #expect(restoredPaused.state == .pausedUntilManualUnlock(reason: "input"))
        #expect(restoredPaused.handle(.beginArm(leaseID: "a", ttlSeconds: 10, now: clock.now)) == [.refused(reason: "paused until manual unlock")])
        let status = machine.status(pluginRegistered: false)
        #expect(status == LockedUseStatus())
    }

    @Test func fullLeaseIsSingleUse() throws {
        let clock = ManualClock()
        var machine = makeMachine(clock)
        arm(&machine, clock)
        guard case let .armed(leaseID, nonce, _, displayCount) = machine.state else { Issue.record("not armed"); return }
        #expect(leaseID == "lease-1" && nonce == leaseNonce && displayCount == 2)
        #expect(machine.status(pluginRegistered: true).guardianReady)

        clock.advance(.seconds(10))
        let granted = try #require(decision(machine.handle(.pluginUnlockCheck(requestNonce: testNonce(1), now: clock.now))))
        #expect(granted == UnlockDecisionResponse(allow: true, nonce: testNonce(1), leaseID: "lease-1", expiresAtEpochMs: epochNow + 20_000))
        guard case let .unlocking(_, consumedBy, _) = machine.state else { Issue.record("not unlocking"); return }
        #expect(consumedBy == testNonce(1))

        // Same lease, fresh nonce: consumed. Same nonce again: replay.
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(2))) == .deny(nonce: testNonce(2), reason: "lease already consumed"))
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(1))) == .deny(nonce: testNonce(1), reason: "nonce replayed"))

        #expect(machine.handle(.sessionBecameActive(now: clock.now)).isEmpty)
        guard case let .active(_, _, turnDeadline) = machine.state else { Issue.record("not active"); return }
        #expect(turnDeadline == clock.now.advanced(by: .seconds(20)))
        #expect(machine.status(pluginRegistered: true).activeLeaseID == "lease-1")
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(3))).allow == false)

        #expect(machine.handle(.turnCompleted(now: clock.now)) == [.revokeLease(leaseID: "lease-1"), .relock(reason: "turn completed")])
        #expect(machine.state == .relocking(reason: "turn completed"))
        #expect(machine.handle(.relockConfirmed(now: clock.now)) == [.dismissGuardian])
        #expect(machine.state == .idle && !machine.pausedUntilManualUnlock)

        // A spent lease identifier can never be re-armed.
        #expect(machine.handle(.beginArm(leaseID: "lease-1", ttlSeconds: 10, now: clock.now)) == [.refused(reason: "lease identifier already used")])
        arm(&machine, clock, leaseID: "lease-2")
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(1))).reason == "nonce replayed")
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(4))).allow)
    }

    @Test func replayAndMalformedNoncesAreRejected() {
        let clock = ManualClock()
        var machine = makeMachine(clock)
        // A nonce is spent even when the check is denied (no lease yet).
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(7))).reason == "no armed lease")
        #expect(machine.hasSpent(nonce: testNonce(7)))
        arm(&machine, clock)
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(7))).reason == "nonce replayed")
        for invalid in ["", "ABCDEF00000000000000000000000000", String(repeating: "a", count: 31), String(repeating: "g", count: 32)] {
            #expect(machine.unlockCheck(UnlockCheckRequest(nonce: invalid)) == .deny(nonce: invalid, reason: "invalid nonce"))
        }
        guard case .armed = machine.state else { Issue.record("lease should remain armed"); return }
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(8))).allow)

        // The spent window is bounded.
        var bounded = makeMachine(clock)
        for value in 0...LeaseStateMachine.nonceWindow { _ = bounded.unlockCheck(UnlockCheckRequest(nonce: testNonce(1000 + value))) }
        #expect(!bounded.hasSpent(nonce: testNonce(1000)))
        #expect(bounded.hasSpent(nonce: testNonce(1001)) && bounded.hasSpent(nonce: testNonce(1000 + LeaseStateMachine.nonceWindow)))
    }

    @Test func expiryAndDeadlinesFailClosed() {
        let clock = ManualClock()
        var machine = makeMachine(clock)
        #expect(machine.handle(.beginArm(leaseID: "x", ttlSeconds: 0, now: clock.now)) == [.refused(reason: "invalid lease TTL")])
        #expect(machine.handle(.beginArm(leaseID: "x", ttlSeconds: 61, now: clock.now)) == [.refused(reason: "invalid lease TTL")])
        #expect(machine.handle(.beginArm(leaseID: "bad id!", ttlSeconds: 5, now: clock.now)) == [.refused(reason: "invalid lease identifier")])

        arm(&machine, clock, leaseID: "short", ttl: 5)
        #expect(machine.handle(.beginArm(leaseID: "other", ttlSeconds: 5, now: clock.now)) == [.refused(reason: "a lease is already in progress")])
        clock.advance(.seconds(5))
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(1))).reason == "lease expired")
        #expect(machine.tick() == [.revokeLease(leaseID: "short"), .relock(reason: "lease expired")])
        _ = machine.handle(.relockConfirmed(now: clock.now))

        // Guardian too late.
        #expect(machine.handle(.beginArm(leaseID: "late", ttlSeconds: 2, now: clock.now)) == [.armGuardian(leaseID: "late")])
        clock.advance(.seconds(3))
        #expect(machine.handle(.guardianReady(leaseID: "late", displayCount: 1, now: clock.now)) ==
            [.revokeLease(leaseID: "late"), .relock(reason: "lease expired before guardian ready")])
        _ = machine.handle(.relockConfirmed(now: clock.now))

        // Session became active only after the lease window: relock.
        arm(&machine, clock, leaseID: "slow", ttl: 3)
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(2))).allow)
        clock.advance(.seconds(3))
        #expect(machine.handle(.sessionBecameActive(now: clock.now)) ==
            [.revokeLease(leaseID: "slow"), .relock(reason: "lease expired before session became active")])
        _ = machine.handle(.relockConfirmed(now: clock.now))

        // Active turn deadline.
        arm(&machine, clock, leaseID: "turn")
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(3))).allow)
        _ = machine.handle(.sessionBecameActive(now: clock.now))
        clock.advance(.seconds(19))
        #expect(machine.tick().isEmpty)
        clock.advance(.seconds(1))
        #expect(machine.tick() == [.revokeLease(leaseID: "turn"), .relock(reason: "turn deadline reached")])
        #expect(!machine.pausedUntilManualUnlock)
    }

    @Test func physicalInputLatchesUntilManualUnlock() {
        let clock = ManualClock()
        var machine = makeMachine(clock)
        arm(&machine, clock)
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(1))).allow)
        _ = machine.handle(.sessionBecameActive(now: clock.now))
        #expect(machine.handle(.hidActivityDetected(reason: "trackpad", now: clock.now)) ==
            [.revokeLease(leaseID: "lease-1"), .relock(reason: "physical input: trackpad"), .persistPause(true)])
        #expect(machine.pausedUntilManualUnlock)
        #expect(machine.status(pluginRegistered: true).pausedUntilManualUnlock)
        #expect(machine.status(pluginRegistered: true).lastRelockReason == "physical input: trackpad")

        // Still relocking: an "unlock" now may be the leased session, so it never clears the latch.
        #expect(machine.handle(.manualUnlockObserved(now: clock.now)).isEmpty)
        #expect(machine.handle(.sessionBecameActive(now: clock.now)).isEmpty)
        #expect(machine.pausedUntilManualUnlock)

        #expect(machine.handle(.relockConfirmed(now: clock.now)) == [.dismissGuardian])
        #expect(machine.state == .pausedUntilManualUnlock(reason: "physical input: trackpad"))
        #expect(machine.handle(.beginArm(leaseID: "again", ttlSeconds: 10, now: clock.now)) == [.refused(reason: "paused until manual unlock")])
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(2))).reason == "paused until manual unlock")
        // Re-enabling configuration does not clear it either.
        #expect(machine.handle(.setConfig(installed: true, enabled: true, brokerPaused: false)).isEmpty)
        #expect(machine.pausedUntilManualUnlock)

        #expect(machine.handle(.manualUnlockObserved(now: clock.now)) == [.persistPause(false)])
        #expect(machine.state == .idle && !machine.pausedUntilManualUnlock)
        #expect(machine.handle(.beginArm(leaseID: "again", ttlSeconds: 10, now: clock.now)) == [.armGuardian(leaseID: "again")])
    }

    @Test func leasedUnlockNeverClearsLatchAndHidAlwaysRelocks() {
        let clock = ManualClock()
        var machine = makeMachine(clock)
        // Latch from an idle machine (guardian reports input before any lease).
        #expect(machine.handle(.hidActivityDetected(reason: "key", now: clock.now)) == [.relock(reason: "physical input: key"), .persistPause(true)])
        _ = machine.handle(.relockConfirmed(now: clock.now))
        // Restored latch + leased unlock attempt: plug-in denied, no transition to active, latch persists.
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(5))).allow == false)
        #expect(machine.handle(.sessionBecameActive(now: clock.now)).isEmpty)
        #expect(machine.pausedUntilManualUnlock)

        // Latch during unlocking.
        var unlocking = makeMachine(clock)
        arm(&unlocking, clock)
        #expect(unlocking.unlockCheck(UnlockCheckRequest(nonce: testNonce(6))).allow)
        let effects = unlocking.handle(.hidActivityDetected(reason: String(repeating: "é", count: 900), now: clock.now))
        #expect(effects.first == .revokeLease(leaseID: "lease-1") && effects.last == .persistPause(true))
        #expect((unlocking.lastRelockReason?.utf8.count ?? .max) <= 1024)
        #expect(unlocking.handle(.manualUnlockObserved(now: clock.now)).isEmpty && unlocking.pausedUntilManualUnlock)

        // Watchdog loss also latches.
        var watched = makeMachine(clock)
        arm(&watched, clock)
        #expect(watched.handle(.watchdogTripped(reason: "heartbeatTimeout", now: clock.now)) ==
            [.revokeLease(leaseID: "lease-1"), .relock(reason: "watchdog: heartbeatTimeout"), .persistPause(true)])
        #expect(watched.pausedUntilManualUnlock)
    }

    @Test func pauseDisableAndHumanPreemptionRevokeLeases() {
        let clock = ManualClock()
        var machine = makeMachine(clock)
        arm(&machine, clock)
        #expect(machine.handle(.brokerPaused(now: clock.now)) == [.revokeLease(leaseID: "lease-1"), .relock(reason: "broker paused")])
        _ = machine.handle(.relockConfirmed(now: clock.now))
        #expect(machine.state == .idle && !machine.pausedUntilManualUnlock)
        #expect(machine.handle(.beginArm(leaseID: "b", ttlSeconds: 10, now: clock.now)) == [.refused(reason: "broker is paused")])
        #expect(machine.handle(.setConfig(installed: true, enabled: true, brokerPaused: false)).isEmpty)

        arm(&machine, clock, leaseID: "b")
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(1))).allow)
        _ = machine.handle(.sessionBecameActive(now: clock.now))
        #expect(machine.handle(.setConfig(installed: true, enabled: false, brokerPaused: false)) ==
            [.revokeLease(leaseID: "b"), .relock(reason: "locked use is disabled")])
        _ = machine.handle(.relockConfirmed(now: clock.now))
        _ = machine.handle(.setConfig(installed: true, enabled: true, brokerPaused: false))

        // A human unlocking while a lease waits cancels it; the guardian is dismissed.
        arm(&machine, clock, leaseID: "c")
        #expect(machine.handle(.manualUnlockObserved(now: clock.now)) == [.revokeLease(leaseID: "c"), .dismissGuardian, .persistPause(false)])
        #expect(machine.state == .idle)
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(2))).allow == false)

        // Guardian for an unknown lease or with no displays.
        #expect(machine.handle(.beginArm(leaseID: "d", ttlSeconds: 10, now: clock.now)) == [.armGuardian(leaseID: "d")])
        #expect(machine.handle(.guardianReady(leaseID: "zzz", displayCount: 1, now: clock.now)) == [.refused(reason: "guardian ready for an unknown lease")])
        #expect(machine.handle(.guardianReady(leaseID: "d", displayCount: 0, now: clock.now)) ==
            [.revokeLease(leaseID: "d"), .relock(reason: "guardian covers no displays")])
    }

    @Test func persistsLatchAndSpentNoncesThroughLeaseStore() throws {
        let clock = ManualClock()
        var machine = makeMachine(clock)
        #expect(machine.unlockCheck(UnlockCheckRequest(nonce: testNonce(42))).allow == false)
        _ = machine.handle(.hidActivityDetected(reason: "mouse", now: clock.now))
        var record = LeaseStore.State()
        machine.persist(into: &record)
        #expect(record.enabled && record.pausedUntilManualUnlock && record.lastRelockReason == "physical input: mouse")
        #expect(record.spentNonces == [try #require(LockedUseWire.nonceUUID(testNonce(42)))])

        let directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("mcl-lease-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LeaseStore(directory: directory)
        try store.save(record)
        let loaded = try #require(try store.load())
        var restored = LeaseStateMachine(restoring: loaded, installed: true, brokerPaused: false, now: { clock.now })
        #expect(restored.pausedUntilManualUnlock && restored.hasSpent(nonce: testNonce(42)))
        #expect(restored.state == .pausedUntilManualUnlock(reason: "physical input: mouse"))
        #expect(restored.unlockCheck(UnlockCheckRequest(nonce: testNonce(42))).reason == "nonce replayed")
        #expect(LockedUseWire.nonceUUID("not-a-nonce") == nil)
    }
}
