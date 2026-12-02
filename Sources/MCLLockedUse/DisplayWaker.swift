import Foundation
import IOKit.pwr_mgt

/// Seam over the two IOKit power-assertion calls so the waker is testable offline.
public protocol PowerAssertionAPI: Sendable {
    func declareUserActivity(name: String, type: IOPMUserActiveType, assertionID: inout IOPMAssertionID) -> IOReturn
    func release(_ assertionID: IOPMAssertionID) -> IOReturn
}

public struct LivePowerAssertionAPI: PowerAssertionAPI {
    public init() {}

    public func declareUserActivity(name: String, type: IOPMUserActiveType, assertionID: inout IOPMAssertionID) -> IOReturn {
        IOPMAssertionDeclareUserActivity(name as CFString, type, &assertionID)
    }

    public func release(_ assertionID: IOPMAssertionID) -> IOReturn {
        IOPMAssertionRelease(assertionID)
    }
}

public protocol DisplayWaking: Sendable {
    /// Declares remote user activity (lights the display). Success is *not* evidence of an unlock request.
    @discardableResult func wake() -> Bool
    func release()
}

/// Wraps `IOPMAssertionDeclareUserActivity(…, kIOPMUserActiveRemote, …)` and owns the resulting assertion.
public final class DisplayWaker: DisplayWaking, @unchecked Sendable {
    public static let assertionName = "Mac Control Lanes locked-use wake"
    private let api: any PowerAssertionAPI
    private let lock = NSLock()
    private var assertionID = IOPMAssertionID(kIOPMNullAssertionID)

    public init(api: any PowerAssertionAPI = LivePowerAssertionAPI()) { self.api = api }

    deinit { release() }

    public var currentAssertionID: IOPMAssertionID { lock.withLock { assertionID } }

    @discardableResult
    public func wake() -> Bool {
        lock.withLock {
            // Passing the existing ID refreshes the same assertion instead of leaking a new one.
            var identifier = assertionID
            guard api.declareUserActivity(name: Self.assertionName, type: kIOPMUserActiveRemote, assertionID: &identifier) == kIOReturnSuccess,
                identifier != IOPMAssertionID(kIOPMNullAssertionID)
            else { return false }
            assertionID = identifier
            return true
        }
    }

    public func release() {
        lock.withLock {
            guard assertionID != IOPMAssertionID(kIOPMNullAssertionID) else { return }
            _ = api.release(assertionID)
            assertionID = IOPMAssertionID(kIOPMNullAssertionID)
        }
    }
}
