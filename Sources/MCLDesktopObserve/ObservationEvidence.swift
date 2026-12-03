import ApplicationServices
import Foundation
import MCLContracts
import Synchronization

public struct ObservationImageGeometry: Sendable {
    public let imageID: String
    public let width: Int
    public let height: Int
    public let scale: Double
    public let cropOrigin: RectValue?

    init(_ payload: ImagePayload) {
        imageID = payload.imageID; width = payload.width; height = payload.height
        scale = payload.scale; cropOrigin = payload.cropOrigin
    }
}

struct BoundAXScan: Sendable {
    let snapshot: SemanticSnapshot
    let element: @MainActor @Sendable (SemanticNode) throws -> AXUIElement
}

protocol BoundAXScanning: DesktopObservationBackend {
    func boundScan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> BoundAXScan?
}

protocol PrivacyScanning: DesktopObservationBackend {
    func privacyCheck(window: WindowDescriptor) throws -> (secure: Bool, complete: Bool)
}

struct ObservationLRU<Key: Hashable, Value> {
    let capacity: Int
    private var entries: [Key: Value] = [:]
    private var recency: [Key] = []

    init(capacity: Int) { precondition(capacity > 0); self.capacity = capacity }

    mutating func value(for key: Key) -> Value? {
        guard let value = entries[key] else { return nil }
        touch(key)
        return value
    }

    mutating func insert(_ value: Value, for key: Key) {
        if entries.updateValue(value, forKey: key) == nil, recency.count == capacity {
            entries.removeValue(forKey: recency.removeFirst())
        }
        touch(key)
    }

    private mutating func touch(_ key: Key) {
        if let index = recency.firstIndex(of: key) { recency.remove(at: index) }
        recency.append(key)
    }
}

final class ObservationLease: Sendable {
    typealias Resolver = @MainActor @Sendable (SemanticNode) throws -> AXUIElement
    let expires: ContinuousClock.Instant
    let now: @Sendable () -> ContinuousClock.Instant
    private let state = Mutex((revoked: false, resolver: Optional<Resolver>.none))

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now; expires = now().advanced(by: .seconds(30))
    }

    func bind(_ resolver: @escaping Resolver) {
        state.withLock { if !$0.revoked { $0.resolver = resolver } }
    }
    func revoke() { state.withLock { $0 = (true, nil) } }
    func check() throws {
        if now() >= expires { revoke(); throw MCLError(code: .staleRef, message: "receipt_expired") }
        guard !state.withLock({ $0.revoked }) else { throw staleEvidence() }
    }

    @MainActor func resolve(_ node: SemanticNode) throws -> AXUIElement {
        try check()
        guard let resolver = state.withLock({ $0.resolver }) else { throw staleEvidence() }
        return try resolver(node)
    }
}

func staleEvidence() -> MCLError { MCLError(code: .staleRef, message: "Observation receipt is not current for this target.") }

public struct ObservationEvidence: Sendable {
    public let receipt: String
    public let window: WindowDescriptor
    public var generation: UInt64 { window.generation }
    public var documentID: String? { window.documentID }
    public let nodes: [SemanticNode]
    public let deliveredRefs: Set<String>
    public let surface: DesktopSurface
    public let complete: Bool
    public let imageGeometry: ObservationImageGeometry?
    public var expires: ContinuousClock.Instant { lease.expires }

    let owner: SessionContext
    let lease: ObservationLease
    let validateWindow: @Sendable () throws -> Void
    var verifyOpaque: @Sendable () throws -> Void = { throw MCLError(code: .securityUnverified, message: "privacy_unverified") }

    public func checkPrivacyForOpaqueHit() throws { try verifyOpaque() }

    public func validate(receipt: String, context: SessionContext) throws {
        guard receipt == self.receipt, context.clientID == owner.clientID, context.generation == generation,
              context.laneID == owner.laneID, context.laneKind == owner.laneKind else { throw staleEvidence() }
        try lease.check()
        do { try validateWindow() } catch { lease.revoke(); throw error }
        try lease.check()
    }

    public func isCurrent(context: SessionContext) -> Bool {
        (try? validate(receipt: receipt, context: context)) != nil
    }

    @MainActor public func resolveLiveAXElement(receipt: String, ref: String, context: SessionContext) throws -> AXUIElement {
        guard deliveredRefs.contains(ref) else { throw staleEvidence() }
        return try resolveNativeElement(receipt: receipt, ref: ref, context: context)
    }

    @MainActor package func resolveNativeElement(receipt: String, ref: String, context: SessionContext) throws -> AXUIElement {
        try Task.checkCancellation()
        try validate(receipt: receipt, context: context)
        let matches = nodes.filter { $0.ref == ref }
        guard matches.count == 1, let node = matches.first else { throw staleEvidence() }
        guard !node.secure else { throw MCLError(code: .secureTextField, message: "Protected accessibility element.") }
        let result: AXUIElement
        do { result = try lease.resolve(node) }
        catch is AXReadFailure { throw MCLError(code: .securityUnverified, message: "Cannot verify live accessibility ancestry and security state.") }
        try validate(receipt: receipt, context: context)
        return result
    }
}
