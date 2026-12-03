import Darwin
import Foundation
import MCLContracts

/// Read-only WindowServer adapter. There is no public non-following Space move API.
@MainActor public final class NativeSpaceInventory: InputSpaceAdapter {
    typealias Connection = @convention(c) () -> UInt32
    typealias CopyDisplays = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private static let framework = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL)
    private var enrolled: [InputScope: [UInt64: String]] = [:]
    public init() {}
    public func list(context: SessionContext) throws -> JSONValue {
        guard let library = Self.framework, let conn = dlsym(library, "SLSMainConnectionID"),
            let copy = dlsym(library, "SLSCopyManagedDisplaySpaces")
        else { throw failure(.unsupported) }
        let connection = unsafeBitCast(conn, to: Connection.self)()
        let getDisplays = unsafeBitCast(copy, to: CopyDisplays.self)
        guard connection != 0, let displays = getDisplays(connection)?.takeRetainedValue() as? [[String: Any]] else {
            throw failure(.visibilityUnverified)
        }
        return try project(displays: displays, scope: InputScope(context))
    }
    func project(displays: [[String: Any]], scope: InputScope) throws -> JSONValue {
        var next: [UInt64: String] = [:]
        var entries: [JSONValue] = []
        for (displayIndex, display) in displays.enumerated() {
            guard let spaces = display["Spaces"] as? [[String: Any]] else { throw failure(.visibilityUnverified) }
            let current = (display["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? UInt64
            for space in spaces {
                guard let id = space["ManagedSpaceID"] as? UInt64, id > 0 else { throw failure(.visibilityUnverified) }
                if next[id] != nil { continue }
                let handle = enrolled[scope]?[id] ?? CompactHandle.make("s")
                next[id] = handle
                var entry: InputArguments = ["space": .string(handle)]
                if let current { entry["current"] = .bool(current == id) }
                if displays.count > 1 { entry["display"] = .int(Int64(displayIndex)) }
                entries.append(.object(entry))
            }
        }
        enrolled[scope] = next
        return .array(entries)
    }
    public func prepareNonFollowingPlacement(window: InputTarget, space: String, context: SessionContext) throws
        -> PreparedInput
    {
        guard enrolled[InputScope(context)]?.values.contains(space) == true else { throw failure(.staleRef) }
        throw failure(.unsupported, "non-following window placement is not qualified on this host")
    }
}
