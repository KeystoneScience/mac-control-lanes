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

final class ObservationLease: Sendable {
    let expires: ContinuousClock.Instant
    let now: @Sendable () -> ContinuousClock.Instant
    private let revoked = Atomic(false)

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now; expires = now().advanced(by: .seconds(30))
    }

    func revoke() { revoked.store(true, ordering: .releasing) }
    func check() throws {
        guard !revoked.load(ordering: .acquiring), now() < expires else { throw staleEvidence() }
    }
}

func staleEvidence() -> MCLError { MCLError(code: .staleRef, message: "Observation receipt is not current for this target.") }

public struct ObservationEvidence: Sendable {
    public let receipt: String
    public let window: WindowDescriptor
    public var generation: UInt64 { window.generation }
    public var documentID: String? { window.documentID }
    public let nodes: [SemanticNode]
    public let surface: DesktopSurface
    public let complete: Bool
    public let imageGeometry: ObservationImageGeometry?
    public var expires: ContinuousClock.Instant { lease.expires }

    let owner: SessionContext
    let lease: ObservationLease
    let validateWindow: @Sendable () throws -> Void
    let element: @MainActor @Sendable (SemanticNode) throws -> AXUIElement

    func validate(receipt: String, context: SessionContext) throws {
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
        try Task.checkCancellation()
        try validate(receipt: receipt, context: context)
        let matches = nodes.filter { $0.ref == ref }
        guard matches.count == 1, let node = matches.first else { throw staleEvidence() }
        guard !node.secure else { throw MCLError(code: .secureTextField, message: "Protected accessibility element.") }
        guard surface != .menu else { throw MCLError(code: .windowTargetUnverified, message: "Application menus are not window-bound.") }
        let result: AXUIElement
        do { result = try element(node) }
        catch is AXReadFailure { throw MCLError(code: .securityUnverified, message: "Cannot verify live accessibility ancestry and security state.") }
        try validate(receipt: receipt, context: context)
        return result
    }
}
