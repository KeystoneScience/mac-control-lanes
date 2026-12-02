import CoreGraphics
import Foundation
import MCLContracts
import Synchronization

public struct InputTarget: Hashable, Sendable {
    public let handle: String
    public let generation: UInt64
    public let process: ProcessIdentity?
    public let windowID: UInt32?
    public init(handle: String, generation: UInt64, process: ProcessIdentity? = nil, windowID: UInt32? = nil) {
        self.handle = handle
        self.generation = generation
        self.process = process
        self.windowID = windowID
    }
}

public struct InputScope: Hashable, Sendable {
    let client: String, lane: String
    let generation: UInt64
    public init(_ context: SessionContext) {
        client = context.clientID
        lane = context.laneID
        generation = context.generation
    }
}

public struct ActivitySample: Sendable {
    public let idle: TimeInterval
    public let lastHardwareInput: TimeInterval
    public init(idle: TimeInterval, lastHardwareInput: TimeInterval) {
        self.idle = idle
        self.lastHardwareInput = lastHardwareInput
    }
    public static func live() -> Self {
        let any = CGEventType(rawValue: UInt32.max)!
        let uptime = ProcessInfo.processInfo.systemUptime
        return Self(
            idle: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any),
            lastHardwareInput: uptime - CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: any))
    }
}

public struct InputFence: Sendable {
    let checkBody: @Sendable () throws -> Void
    public func check() throws {
        try Task.checkCancellation()
        try checkBody()
    }
}

public actor ForegroundLeaseManager {
    public static let shared = ForegroundLeaseManager()
    public typealias Probe = @Sendable () -> ActivitySample
    struct Grant {
        let scope: InputScope, target: InputTarget, digest: String, expiry: ContinuousClock.Instant
    }
    struct Lease: Sendable {
        let id: UUID
        let fence: InputFence
        fileprivate let validity: LeaseValidity
    }
    private struct Held {
        let target: InputTarget
        let exclusive: Bool
    }
    private var grants: [String: Grant] = [:]
    private var held: [UUID: Held] = [:]
    private let probe: Probe
    private let minimumIdle: TimeInterval
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(
        minimumIdle: TimeInterval = 3, probe: @escaping Probe = ActivitySample.live,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.minimumIdle = minimumIdle
        self.probe = probe
        self.now = now
    }

    /// Host approval callback only; this capability is not an MCP tool.
    public func issueGrant(
        context: SessionContext, target: InputTarget, intentDigest: String, lifetime: Duration = .seconds(30)
    ) throws -> String {
        guard context.allowForeground, lifetime > .zero, lifetime <= .seconds(60) else {
            throw failure(.foregroundDisallowed)
        }
        let now = now()
        grants = grants.filter { $0.value.expiry > now }
        let token = UUID().uuidString
        grants[token] = Grant(scope: InputScope(context), target: target, digest: intentDigest, expiry: now + lifetime)
        return token
    }

    func acquire(_ target: InputTarget, context: SessionContext, exclusive: Bool, digest: String, token: String?) throws
        -> Lease
    {
        if exclusive && !context.allowForeground { throw failure(.foregroundDisallowed) }
        guard !held.values.contains(where: { exclusive || $0.exclusive }) else { throw failure(.busy) }
        if let process = target.process, held.values.contains(where: { $0.target.process == process }) {
            throw failure(.busy)
        }
        guard
            !held.values.contains(where: {
                $0.target.handle == target.handle || (target.windowID != nil && $0.target.windowID == target.windowID)
            })
        else { throw failure(.busy) }
        let validity = LeaseValidity()
        var fence = InputFence(checkBody: { try validity.check() })
        if exclusive {
            guard let token, let grant = grants[token], grant.scope == InputScope(context), grant.target == target,
                grant.digest == digest, grant.expiry > now()
            else { throw failure(.needsForeground) }
            let initial = probe()
            guard initial.idle.isFinite, initial.lastHardwareInput.isFinite, initial.idle >= minimumIdle else {
                throw failure(.busy, "human_active")
            }
            fence = InputFence { [probe, now] in
                try validity.check()
                let sample = probe()
                guard sample.lastHardwareInput.isFinite,
                    abs(sample.lastHardwareInput - initial.lastHardwareInput) < 0.002
                else {
                    throw failure(.busy, "human_intervention")
                }
                guard grant.expiry > now() else { throw failure(.needsForeground, "grant_expired") }
            }
            grants.removeValue(forKey: token)
        }
        let id = UUID()
        held[id] = Held(target: target, exclusive: exclusive)
        return Lease(id: id, fence: fence, validity: validity)
    }

    func release(_ lease: Lease) {
        if held.removeValue(forKey: lease.id) != nil { lease.validity.revoke() }
    }
}

private final class LeaseValidity: Sendable {
    let live = Mutex(true)
    func check() throws { if !live.withLock({ $0 }) { throw failure(.staleRef) } }
    func revoke() { live.withLock { $0 = false } }
}
