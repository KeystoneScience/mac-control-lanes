import CoreGraphics
import Foundation
import MCLContracts

public struct SessionEvidence: Sendable {
    public let locked: Bool?
    public let onConsole: Bool?
    public let loginDone: Bool?

    public init(locked: Bool? = nil, onConsole: Bool?, loginDone: Bool?) {
        self.locked = locked
        self.onConsole = onConsole
        self.loginDone = loginDone
    }
}

public typealias SessionProbeProvider = @Sendable () -> SessionEvidence?

public struct SessionOracle: Sendable {
    private let provider: SessionProbeProvider

    public init(provider: @escaping SessionProbeProvider) { self.provider = provider }

    public init() {
        self.init {
            guard let dictionary = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
            return Self.evidence(from: dictionary)
        }
    }

    static func evidence(from dictionary: [String: Any]) -> SessionEvidence? {
        func flag(_ key: String) -> Bool? {
            guard let number = dictionary[key] as? NSNumber, number == 0 || number == 1 else { return nil }
            return number.boolValue
        }
        let lockKey = "CGSSessionScreenIsLocked"
        guard dictionary[lockKey] == nil || flag(lockKey) != nil else { return nil }
        return SessionEvidence(locked: flag(lockKey), onConsole: flag(kCGSessionOnConsoleKey as String),
                               loginDone: flag(kCGSessionLoginDoneKey as String))
    }

    public func currentState() -> GUISessionState {
        guard let evidence = provider() else { return .unknown }
        if evidence.locked == true { return .locked }
        if evidence.onConsole == false || evidence.loginDone == false { return .inactive }
        guard evidence.onConsole == true, evidence.loginDone == true else { return .unknown }
        return .active
    }
}
