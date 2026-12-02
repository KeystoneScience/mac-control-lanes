import ApplicationServices
import Foundation
import MCLContracts
import Synchronization
import os

public protocol DesktopObservationBackend: Sendable {
    func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) throws -> [WindowDescriptor]
    func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> SemanticSnapshot?
    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload
}

public struct NativeDesktopObservationBackend: DesktopObservationBackend {
    private let references = OSAllocatedUnfairLock(uncheckedState: [String: [AXUIElement: String]]())
    public init() {}

    public func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) throws -> [WindowDescriptor] {
        try NativeWindows.inventory(bundleID: bundleID, windowID: windowID, accessibility: accessibility)
    }

    public func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> SemanticSnapshot? {
        let key = window.handle + ":" + surface.rawValue
        return try references.withLockUnchecked { cache in
            let previous = cache[key] ?? [:]
            var next: [AXUIElement: String] = [:]
            let result = try AXScanner().native(window: window, surface: surface, lane: lane) { element in
                let ref = previous[element] ?? "ax_" + UUID().uuidString
                next[element] = ref
                return ref
            }
            if cache.count >= 32, cache[key] == nil { cache.removeAll() }
            cache[key] = next
            return result
        }
    }

    public func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload {
        try await WindowCapturer().capture(window: window, crop: crop, maxEdge: maxEdge, preflight: preflight)
    }
}

public actor DesktopObserverService: DesktopObserverProtocol {
    private let owner: SessionContext
    private let projector: any SemanticProjectorProtocol
    private let oracle: SessionOracle
    private let permissions: PermissionProbe
    private let backend: any DesktopObservationBackend
    private var resolver = WindowResolver()
    private let sessionEpoch = Atomic<UInt64>(0)
    private var resolverEpoch: UInt64 = 0
    private var deliveredViews: [(receipt: String, target: String, surface: DesktopSurface)] = []

    public init(context: SessionContext, projector: any SemanticProjectorProtocol, oracle: SessionOracle = SessionOracle(),
                permissions: PermissionProbe = PermissionProbe(), backend: any DesktopObservationBackend = NativeDesktopObservationBackend()) {
        self.owner = context
        self.projector = projector
        self.oracle = oracle
        self.permissions = permissions
        self.backend = backend
    }

    private nonisolated func sampleState() -> GUISessionState {
        let state = oracle.currentState()
        if state != .active { sessionEpoch.wrappingAdd(1, ordering: .relaxed) }
        return state
    }

    public nonisolated func currentStatus() -> SystemStatusReport {
        SystemStatusReport(sessionState: sampleState(), permissions: permissions.currentPermissions(), allowForegroundDefault: owner.allowForeground)
    }

    private static func requireActive(_ state: GUISessionState) throws {
        switch state {
        case .active: return
        case .locked: throw MCLError(code: .sessionLocked, message: "The GUI session is locked.")
        case .inactive: throw MCLError(code: .sessionInactive, message: "The GUI session is inactive.")
        case .unknown: throw MCLError(code: .sessionUnknown, message: "The GUI session cannot be verified.")
        }
    }

    private func gate() throws {
        try Task.checkCancellation()
        let state = sampleState()
        let epoch = sessionEpoch.load(ordering: .relaxed)
        if resolverEpoch != epoch { resolver = WindowResolver(); deliveredViews.removeAll(); resolverEpoch = epoch }
        try Self.requireActive(state)
    }

    public func listWindows(appBundleID: String?) throws -> [WindowDescriptor] {
        try gate()
        let rows = try backend.inventory(bundleID: appBundleID, windowID: nil, accessibility: permissions.currentPermissions().accessibility == .granted)
        try gate()
        return try resolver.list(rows.filter { appBundleID == nil || $0.process.bundleID == appBundleID }, bundleID: appBundleID, context: owner)
    }

    private func resolve(_ token: String) throws -> WindowDescriptor {
        try gate()
        let id = try resolver.windowID(token, context: owner)
        let rows = try backend.inventory(bundleID: nil, windowID: id, accessibility: permissions.currentPermissions().accessibility == .granted)
        try gate()
        return try resolver.validate(token, rows: rows, context: owner)
    }

    private func protected(_ window: WindowDescriptor) -> Bool {
        let bundle = window.process.bundleID.lowercased()
        return ["com.apple.securityagent", "com.apple.security.keychain-circle-notification", "com.apple.keychainaccess",
                "com.apple.passwords", "com.apple.coreautha", "com.apple.localAuthentication.uiagent".lowercased()].contains(bundle)
            || AXKind.sensitive(window.title)
    }

    public func observeWindow(windowHandle: String, surface: String = "window", sinceReceipt: String? = nil, find: FindQuery? = nil,
                              includeImage: Bool = false, crop: RectValue? = nil, maxEdge: Int? = nil, context: SessionContext) async throws -> MCPCallResult {
        try gate()
        guard context.clientID == owner.clientID, context.laneID == owner.laneID, context.laneKind == owner.laneKind,
              context.generation == owner.generation else { throw MCLError(code: .staleRef, message: "Handle belongs to a different observation session.") }
        guard let scope = DesktopSurface(rawValue: surface), includeImage || (crop == nil && maxEdge == nil) else {
            throw MCLError(code: .invalidRequest, message: "Unknown surface or image options without an image request.")
        }
        let window = try resolve(windowHandle)
        guard !protected(window) else { throw MCLError(code: .protectedSurface, message: "Protected window.") }
        if includeImage { _ = try WindowCapturer.geometry(bounds: window.bounds, crop: crop, maxEdge: maxEdge) }
        let grants = permissions.currentPermissions()
        if grants.accessibility != .granted && (!includeImage || scope != .window) {
            throw MCLError(code: .permissionDenied, message: "Accessibility permission is not granted.")
        }
        let snapshot: SemanticSnapshot?
        do { snapshot = grants.accessibility == .granted ? try backend.scan(window: window, surface: scope, lane: owner.laneID) : nil }
        catch let error as MCLError { try gate(); throw error }
        catch { try gate(); throw MCLError(code: .windowTargetUnverified, message: "Scoped accessibility query failed.") }
        try gate()
        if snapshot == nil && scope != .window { throw MCLError(code: .windowTargetUnverified, message: "No exact AX root for this surface.") }

        func revalidate() throws {
            let latest = try resolve(windowHandle)
            guard !protected(latest) else { throw MCLError(code: .protectedSurface, message: "Window became protected.") }
            guard latest.bounds == window.bounds, latest.isMinimized == window.isMinimized,
                  latest.isOnScreen == window.isOnScreen, latest.isShelved == window.isShelved else {
                throw MCLError(code: .visibilityUnverified, message: "Window geometry or visibility changed during observation.")
            }
        }
        try revalidate()
        var image: ImagePayload?
        var imageOmission: String?
        if includeImage {
            if scope != .window { imageOmission = "no_exact_surface_pixels" }
            else if snapshot?.nodes.contains(where: \.secure) == true { imageOmission = "secure_content" }
            else if snapshot?.complete == false { imageOmission = "incomplete_privacy_scan" }
            else if grants.screenRecording != .granted { imageOmission = "screen_recording_denied" }
            else if window.isMinimized || window.isShelved { imageOmission = "window_offstage" }
            else {
                let check: @Sendable () throws -> Void = { [self, permissions] in
                    try Task.checkCancellation()
                    try Self.requireActive(sampleState())
                    guard permissions.currentPermissions().screenRecording == .granted else { throw MCLError(code: .permissionDenied, message: "Screen recording not granted.") }
                }
                do { image = try await backend.capture(window: window, crop: crop, maxEdge: maxEdge, preflight: check) }
                catch let error as MCLError { try gate(); throw error }
                catch { try gate(); throw MCLError(code: .windowTargetUnverified, message: "Exact window capture failed.") }
                try revalidate()
                if snapshot != nil {
                    let after = try? backend.scan(window: window, surface: .window, lane: owner.laneID)
                    if after?.complete != true || after?.nodes.contains(where: \.secure) == true {
                        image = nil
                        imageOmission = "privacy_changed"
                    }
                    try revalidate()
                }
            }
        }
        if snapshot == nil && imageOmission == "screen_recording_denied" {
            throw MCLError(code: .permissionDenied, message: "Exact AX and window pixels are both unavailable.")
        }
        var metadata: [String: JSONValue] = ["window": .string(windowHandle), "surface": .string(surface),
                                             "coverage": .string(snapshot == nil ? "pixels_only" : "exact_ax"),
                                             "complete": .bool(snapshot?.complete ?? false)]
        let text: String
        if let snapshot {
            if let why = snapshot.truncatedBy { metadata["truncatedBy"] = .string(why) }
            if let find {
                let hits = await projector.find(snapshot: snapshot, query: find)
                text = hits.compactText
                metadata["receipt"] = .string(hits.receipt)
                metadata["findCoverage"] = .string(hits.coverage)
                if let cursor = hits.cursor { metadata["cursor"] = .string(cursor) }
            } else {
                let baseline = deliveredViews.last { $0.receipt == sinceReceipt && $0.target == windowHandle && $0.surface == scope }
                let view = await projector.project(snapshot: snapshot, clientID: context.clientID, sinceReceipt: baseline?.receipt, budget: ProjectionBudget())
                text = view.compactText
                metadata["receipt"] = .string(view.receipt)
                metadata["mode"] = .string(view.mode)
                metadata["complete"] = .bool(view.complete && snapshot.complete)
                if let cursor = view.cursor { metadata["cursor"] = .string(cursor) }
            }
        } else {
            text = "pixels_only: exact accessibility window unavailable"
            metadata["truncatedBy"] = .string("exact_ax_unavailable")
        }
        var content: [MCPContentBlock] = [.text(text + (imageOmission.map { "\nimage withheld: " + $0 } ?? ""))]
        if let why = imageOmission { metadata["imageOmission"] = .string(why) }
        if let image {
            try gate()
            let payload = await projector.deduplicateImage(clientID: context.clientID, targetHandle: windowHandle, payload: image, force: false)
            var info: [String: JSONValue] = ["imageID": .string(payload.imageID), "mimeType": .string(payload.mimeType), "sha256": .string(payload.sha256),
                                             "width": .int(Int64(payload.width)), "height": .int(Int64(payload.height)), "scale": .double(payload.scale), "sameImage": .bool(payload.sameImage)]
            if let origin = payload.cropOrigin { info["cropOrigin"] = .array([origin.x, origin.y, origin.width, origin.height].map(JSONValue.double)) }
            metadata["image"] = .object(info)
            if let base64 = payload.dataBase64, !payload.sameImage { content.append(.image(dataBase64: base64, mimeType: payload.mimeType)) }
        }
        try revalidate()
        let finalGrants = permissions.currentPermissions()
        guard snapshot == nil || finalGrants.accessibility == .granted, image == nil || finalGrants.screenRecording == .granted else {
            throw MCLError(code: .permissionDenied, message: "Observation permission changed.")
        }
        try gate()
        if find == nil, let receipt = metadata["receipt"]?.stringValue {
            deliveredViews.removeAll { $0.receipt == receipt }
            if deliveredViews.count == 64 { deliveredViews.removeFirst() }
            deliveredViews.append((receipt, windowHandle, scope))
        }
        return MCPCallResult(content: content, structuredContent: .object(metadata))
    }
}
