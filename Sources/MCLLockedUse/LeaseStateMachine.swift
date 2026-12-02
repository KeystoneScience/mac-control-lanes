import Foundation
import MCLContracts

/// The single authority for locked-use leases. Pure and deterministic: no I/O, no clocks other than the
/// injected ones, and every side effect is returned as an `Effect` for the coordinator to perform.
///
/// Hard invariants:
/// - Default OFF: nothing arms or unlocks unless `installed && enabled && !brokerPaused && !pausedUntilManualUnlock`.
/// - A lease is consumed by the first plug-in check that allows it; every later check for it is denied.
/// - Every request nonce is spent on first sight (allowed or not); a reused nonce is always denied.
/// - Physical input (and watchdog loss) relocks and latches `pausedUntilManualUnlock`, which only an
///   observed lease-less manual unlock clears.
public struct LeaseStateMachine: Sendable {
    public typealias Instant = ContinuousClock.Instant

    public enum State: Equatable, Sendable {
        case idle
        /// Guardian requested; `nonce` is the lease's own host-generated nonce.
        case arming(leaseID: String, nonce: String, expiresAt: Instant)
        case armed(leaseID: String, nonce: String, expiresAt: Instant, displayCount: Int)
        /// Lease consumed by the plug-in check whose request nonce is `nonce`.
        case unlocking(leaseID: String, nonce: String, expiresAt: Instant)
        case active(leaseID: String, expiresAt: Instant, turnDeadline: Instant)
        case relocking(reason: String)
        case pausedUntilManualUnlock(reason: String)

        public var leaseID: String? {
            switch self {
            case let .arming(id, _, _), let .armed(id, _, _, _), let .unlocking(id, _, _), let .active(id, _, _): id
            case .idle, .relocking, .pausedUntilManualUnlock: nil
            }
        }
    }

    public enum Event: Sendable {
        case beginArm(leaseID: String, ttlSeconds: Int, now: Instant)
        case guardianReady(leaseID: String, displayCount: Int, now: Instant)
        case pluginUnlockCheck(requestNonce: String, now: Instant)
        case sessionBecameActive(now: Instant)
        case turnCompleted(now: Instant)
        case hidActivityDetected(reason: String, now: Instant)
        case brokerPaused(now: Instant)
        case watchdogTripped(reason: String, now: Instant)
        case relockConfirmed(now: Instant)
        case manualUnlockObserved(now: Instant)
        case setConfig(installed: Bool, enabled: Bool, brokerPaused: Bool)
        /// Expiry sweep; `tick()` sends it with the injected clock.
        case tick(now: Instant)
    }

    public enum Effect: Equatable, Sendable {
        case armGuardian(leaseID: String)
        case wakeDisplay
        case unlockDecision(UnlockDecisionResponse)
        case revokeLease(leaseID: String)
        case relock(reason: String)
        case dismissGuardian
        case persistPause(Bool)
        case refused(reason: String)
    }

    public struct Configuration: Equatable, Sendable {
        public var installed: Bool
        public var enabled: Bool
        public var brokerPaused: Bool
        public init(installed: Bool = false, enabled: Bool = false, brokerPaused: Bool = false) {
            self.installed = installed
            self.enabled = enabled
            self.brokerPaused = brokerPaused
        }
    }

    public static let maximumLeaseTTLSeconds = 60
    public static let nonceWindow = LeaseStore.spentNonceLimit
    public static let leaseIDWindow = 256

    public private(set) var state: State = .idle
    public private(set) var configuration: Configuration
    public private(set) var pausedUntilManualUnlock: Bool
    public private(set) var lastRelockReason: String?
    public let maximumTurnDuration: Duration
    private var spentNonces: [String] = []
    private var spentNonceSet: Set<String> = []
    private var usedLeaseIDs: [String] = []
    private var usedLeaseIDSet: Set<String> = []
    private let now: @Sendable () -> Instant
    private let epochMilliseconds: @Sendable () -> Int64
    private let makeNonce: @Sendable () -> String

    public init(
        configuration: Configuration = .init(),
        pausedUntilManualUnlock: Bool = false,
        lastRelockReason: String? = nil,
        maximumTurnDuration: Duration = .seconds(60),
        now: @escaping @Sendable () -> Instant = { ContinuousClock.now },
        epochMilliseconds: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
        makeNonce: @escaping @Sendable () -> String = LockedUseWire.makeNonce
    ) {
        self.configuration = configuration
        self.pausedUntilManualUnlock = pausedUntilManualUnlock
        self.lastRelockReason = lastRelockReason
        self.maximumTurnDuration = min(max(maximumTurnDuration, .seconds(1)), .seconds(60))
        self.now = now
        self.epochMilliseconds = epochMilliseconds
        self.makeNonce = makeNonce
        if pausedUntilManualUnlock { state = .pausedUntilManualUnlock(reason: lastRelockReason ?? "restored pause") }
    }

    /// Restores persisted policy from `LeaseStore`. `installed`/`brokerPaused` come from the live system.
    public init(
        restoring stored: LeaseStore.State, installed: Bool, brokerPaused: Bool,
        maximumTurnDuration: Duration = .seconds(60),
        now: @escaping @Sendable () -> Instant = { ContinuousClock.now },
        epochMilliseconds: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
        makeNonce: @escaping @Sendable () -> String = LockedUseWire.makeNonce
    ) {
        self.init(
            configuration: .init(installed: installed, enabled: stored.enabled, brokerPaused: brokerPaused),
            pausedUntilManualUnlock: stored.pausedUntilManualUnlock, lastRelockReason: stored.lastRelockReason,
            maximumTurnDuration: maximumTurnDuration, now: now, epochMilliseconds: epochMilliseconds, makeNonce: makeNonce
        )
        for uuid in stored.spentNonces { remember(nonce: Self.hex(uuid)) }
    }

    /// Writes the durable subset (enable flag, pause latch, reason, spent nonce window) into a store record.
    public func persist(into stored: inout LeaseStore.State) {
        stored.enabled = configuration.enabled
        stored.pausedUntilManualUnlock = pausedUntilManualUnlock
        stored.lastRelockReason = lastRelockReason
        for nonce in spentNonces { if let uuid = LockedUseWire.nonceUUID(nonce) { stored.recordSpent(uuid) } }
    }

    public func status(pluginRegistered: Bool) -> LockedUseStatus {
        let guardianReady: Bool = switch state {
        case .armed, .unlocking, .active: true
        default: false
        }
        return LockedUseStatus(
            installed: configuration.installed, enabled: configuration.enabled, pluginRegistered: pluginRegistered,
            pausedUntilManualUnlock: pausedUntilManualUnlock, guardianReady: guardianReady,
            activeLeaseID: state.leaseID, lastRelockReason: lastRelockReason
        )
    }

    public var currentTime: Instant { now() }

    public func hasSpent(nonce: String) -> Bool { spentNonceSet.contains(nonce) }

    /// Why a new lease would be refused right now, or `nil` if policy allows one.
    public var refusalReason: String? {
        if !configuration.installed { return "locked use is not installed" }
        if !configuration.enabled { return "locked use is disabled" }
        if configuration.brokerPaused { return "broker is paused" }
        if pausedUntilManualUnlock { return "paused until manual unlock" }
        return nil
    }

    // MARK: - Transitions

    public mutating func tick() -> [Effect] { handle(.tick(now: now())) }

    /// Convenience for the lease server: returns the decision to send back for `request`.
    public mutating func unlockCheck(_ request: UnlockCheckRequest, now instant: Instant? = nil) -> UnlockDecisionResponse {
        for case let .unlockDecision(response) in handle(.pluginUnlockCheck(requestNonce: request.nonce, now: instant ?? now())) {
            return response
        }
        return .deny(nonce: request.nonce, reason: "no decision")
    }

    @discardableResult
    public mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case let .beginArm(leaseID, ttlSeconds, now):
            return beginArm(leaseID: leaseID, ttlSeconds: ttlSeconds, now: now)
        case let .guardianReady(leaseID, displayCount, now):
            return guardianReady(leaseID: leaseID, displayCount: displayCount, now: now)
        case let .pluginUnlockCheck(requestNonce, now):
            return [.unlockDecision(pluginUnlockCheck(requestNonce: requestNonce, now: now))]
        case let .sessionBecameActive(now):
            guard case let .unlocking(leaseID, _, expiresAt) = state else { return [] }
            if let reason = refusalReason { return relock(revoking: leaseID, reason: reason) }
            guard now < expiresAt else { return relock(revoking: leaseID, reason: "lease expired before session became active") }
            state = .active(leaseID: leaseID, expiresAt: expiresAt, turnDeadline: now.advanced(by: maximumTurnDuration))
            return []
        case .turnCompleted:
            guard let leaseID = state.leaseID else { return [] }
            return relock(revoking: leaseID, reason: "turn completed")
        case let .hidActivityDetected(reason, _):
            return latchPause(reason: "physical input: \(reason)")
        case .brokerPaused:
            configuration.brokerPaused = true
            guard let leaseID = state.leaseID else { return [] }
            return relock(revoking: leaseID, reason: "broker paused")
        case let .watchdogTripped(reason, _):
            return latchPause(reason: "watchdog: \(reason)")
        case .relockConfirmed:
            guard case let .relocking(reason) = state else { return [] }
            state = pausedUntilManualUnlock ? .pausedUntilManualUnlock(reason: reason) : .idle
            return [.dismissGuardian]
        case .manualUnlockObserved:
            return manualUnlockObserved()
        case let .setConfig(installed, enabled, brokerPaused):
            configuration = .init(installed: installed, enabled: enabled, brokerPaused: brokerPaused)
            guard let leaseID = state.leaseID, let reason = refusalReason else { return [] }
            return relock(revoking: leaseID, reason: reason)
        case let .tick(now):
            switch state {
            case let .arming(leaseID, _, expiresAt), let .armed(leaseID, _, expiresAt, _), let .unlocking(leaseID, _, expiresAt):
                return now >= expiresAt ? relock(revoking: leaseID, reason: "lease expired") : []
            case let .active(leaseID, _, turnDeadline):
                return now >= turnDeadline ? relock(revoking: leaseID, reason: "turn deadline reached") : []
            case .idle, .relocking, .pausedUntilManualUnlock:
                return []
            }
        }
    }

    private mutating func beginArm(leaseID: String, ttlSeconds: Int, now: Instant) -> [Effect] {
        if let reason = refusalReason { return [.refused(reason: reason)] }
        guard state == .idle else { return [.refused(reason: "a lease is already in progress")] }
        guard Self.isValidLeaseID(leaseID) else { return [.refused(reason: "invalid lease identifier")] }
        guard !usedLeaseIDSet.contains(leaseID) else { return [.refused(reason: "lease identifier already used")] }
        guard (1...Self.maximumLeaseTTLSeconds).contains(ttlSeconds) else { return [.refused(reason: "invalid lease TTL")] }
        remember(leaseID: leaseID)
        state = .arming(leaseID: leaseID, nonce: makeNonce(), expiresAt: now.advanced(by: .seconds(ttlSeconds)))
        return [.armGuardian(leaseID: leaseID)]
    }

    private mutating func guardianReady(leaseID: String, displayCount: Int, now: Instant) -> [Effect] {
        guard case let .arming(current, nonce, expiresAt) = state, current == leaseID else {
            return [.refused(reason: "guardian ready for an unknown lease")]
        }
        if let reason = refusalReason { return relock(revoking: current, reason: reason) }
        guard now < expiresAt else { return relock(revoking: current, reason: "lease expired before guardian ready") }
        guard displayCount >= 1 else { return relock(revoking: current, reason: "guardian covers no displays") }
        state = .armed(leaseID: current, nonce: nonce, expiresAt: expiresAt, displayCount: displayCount)
        return [.wakeDisplay]
    }

    private mutating func pluginUnlockCheck(requestNonce: String, now: Instant) -> UnlockDecisionResponse {
        guard LockedUseWire.isValidNonce(requestNonce) else { return .deny(nonce: requestNonce, reason: "invalid nonce") }
        guard !spentNonceSet.contains(requestNonce) else { return .deny(nonce: requestNonce, reason: "nonce replayed") }
        remember(nonce: requestNonce)
        if let reason = refusalReason { return .deny(nonce: requestNonce, reason: reason) }
        switch state {
        case let .armed(leaseID, _, expiresAt, _):
            guard now < expiresAt else { return .deny(nonce: requestNonce, reason: "lease expired") }
            state = .unlocking(leaseID: leaseID, nonce: requestNonce, expiresAt: expiresAt)
            let remaining = now.duration(to: expiresAt).components
            let remainingMs = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            return UnlockDecisionResponse(
                allow: true, nonce: requestNonce, leaseID: leaseID, expiresAtEpochMs: epochMilliseconds() + remainingMs
            )
        case .unlocking:
            return .deny(nonce: requestNonce, reason: "lease already consumed")
        default:
            return .deny(nonce: requestNonce, reason: "no armed lease")
        }
    }

    private mutating func manualUnlockObserved() -> [Effect] {
        switch state {
        case .unlocking, .active, .relocking:
            // The console may still be the leased session; a leased unlock never clears the latch.
            return []
        case let .arming(leaseID, _, _), let .armed(leaseID, _, _, _):
            // A human unlocked while a lease waited: cancel the lease, the human owns the session.
            state = .idle
            setPause(false)
            return [.revokeLease(leaseID: leaseID), .dismissGuardian, .persistPause(false)]
        case .idle, .pausedUntilManualUnlock:
            state = .idle
            let wasPaused = pausedUntilManualUnlock
            setPause(false)
            return wasPaused ? [.persistPause(false)] : []
        }
    }

    private mutating func latchPause(reason raw: String) -> [Effect] {
        let reason = Self.bounded(raw)
        var effects: [Effect] = []
        if let leaseID = state.leaseID { effects.append(.revokeLease(leaseID: leaseID)) }
        effects.append(.relock(reason: reason))
        setPause(true)
        effects.append(.persistPause(true))
        lastRelockReason = reason
        state = .relocking(reason: reason)
        return effects
    }

    private mutating func relock(revoking leaseID: String, reason raw: String) -> [Effect] {
        let reason = Self.bounded(raw)
        lastRelockReason = reason
        state = .relocking(reason: reason)
        return [.revokeLease(leaseID: leaseID), .relock(reason: reason)]
    }

    private mutating func setPause(_ paused: Bool) { pausedUntilManualUnlock = paused }

    private mutating func remember(nonce: String) {
        guard spentNonceSet.insert(nonce).inserted else { return }
        spentNonces.append(nonce)
        if spentNonces.count > Self.nonceWindow { spentNonceSet.remove(spentNonces.removeFirst()) }
    }

    private mutating func remember(leaseID: String) {
        guard usedLeaseIDSet.insert(leaseID).inserted else { return }
        usedLeaseIDs.append(leaseID)
        if usedLeaseIDs.count > Self.leaseIDWindow { usedLeaseIDSet.remove(usedLeaseIDs.removeFirst()) }
    }

    /// Keeps reasons within `LeaseStore`'s 1 KiB bound without splitting a character.
    static func bounded(_ reason: String, limit: Int = 1024) -> String {
        var result = ""
        for character in reason {
            guard result.utf8.count + character.utf8.count <= limit else { break }
            result.append(character)
        }
        return result
    }

    static func isValidLeaseID(_ id: String) -> Bool {
        let allowed = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.".utf8
        return (1...128).contains(id.utf8.count) && id.utf8.allSatisfy(allowed.contains)
    }

    private static func hex(_ uuid: UUID) -> String {
        withUnsafeBytes(of: uuid.uuid) { $0.map { String(format: "%02x", $0) }.joined() }
    }
}
