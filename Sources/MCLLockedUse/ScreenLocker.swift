import Darwin

public enum LockRequestOutcome: Equatable, Sendable {
    case requested
    case unavailable
}

public protocol ScreenLocking: Sendable {
    func requestLock() -> LockRequestOutcome
}

public struct LiveScreenLocker: ScreenLocking {
    public init() {}

    public func requestLock() -> LockRequestOutcome {
        Self.request(using: Self.lockFunction)
    }

    static func request(using invoke: LockFunction?) -> LockRequestOutcome {
        guard let invoke else { return .unavailable }
        invoke()
        return .requested
    }

    typealias LockFunction = @convention(c) () -> Void

    private static let lockFunction: LockFunction? = {
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let symbol = dlsym(handle, "SACLockScreenImmediate") else {
            dlclose(handle)
            return nil
        }
        return unsafeBitCast(symbol, to: LockFunction.self)
    }()
}
