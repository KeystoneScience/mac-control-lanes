#if MCL_INTEGRATED_TRANSPORTS
import AppKit
import Foundation
import MCLContracts
import MCLDesktopInput
import MCLDesktopObserve

@MainActor final class IntegratedDesktopSessions: DesktopInputProtocol {
    private struct Session {
        let observer: DesktopObserverService, driver: ObservationInputBridge, input: DesktopInputService
    }
    private let projector: any SemanticProjectorProtocol, router: any AppRouterProtocol
    private let journal: RequestLedger, oracle: SessionOracle, permissions: PermissionProbe
    private let makeBackend: () -> any DesktopObservationBackend, makeBridge: () -> ObservationInputBridge
    private let lockedSessionHandler: (@Sendable (SessionContext) async throws -> Bool)?
    private var sessions: [InputScope: Session] = [:]

    init(projector: any SemanticProjectorProtocol, router: any AppRouterProtocol, journal: RequestLedger,
         oracle: SessionOracle, permissions: PermissionProbe,
         makeBackend: @escaping () -> any DesktopObservationBackend = { NativeDesktopObservationBackend() },
         makeBridge: (() -> ObservationInputBridge)? = nil,
         lockedSessionHandler: (@Sendable (SessionContext) async throws -> Bool)? = nil) {
        self.projector = projector; self.router = router; self.journal = journal; self.oracle = oracle; self.permissions = permissions
        self.makeBackend = makeBackend; self.makeBridge = makeBridge ?? { ObservationInputBridge(router: router) }
        self.lockedSessionHandler = lockedSessionHandler
    }

    private func session(_ context: SessionContext) -> Session {
        let key = InputScope(context)
        if let existing = sessions[key] { return existing }
        let driver = makeBridge()
        let handler = context.laneKind == .desktop ? lockedSessionHandler : nil
        let session = Session(observer: DesktopObserverService(context: context, projector: projector, oracle: oracle, permissions: permissions,
                                                               backend: makeBackend(), lockedSessionHandler: handler),
                              driver: driver, input: DesktopInputService(
                                driver: driver, router: router, ledger: journal, allowImplicitForeground: true))
        sessions[key] = session
        return session
    }

    func retire(_ context: SessionContext) { sessions.removeValue(forKey: InputScope(context)) }

    func observe(_ args: [String: JSONValue], context: SessionContext) async throws -> MCPCallResult {
        guard let requestedWindow = args["window"]?.stringValue else { throw MCLError(code: .invalidRequest, message: "Missing window.") }
        let service = session(context), image = args["image"]
        let window: String
        if requestedWindow == "frontmost" {
            let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let listed = try await service.observer.listWindows(appBundleID: nil)
            try service.driver.registerListedWindows(listed, context: context)
            guard let chosen = listed.first(where: { $0.isOnScreen && $0.process.bundleID == frontBundle })
                ?? listed.first(where: \.isOnScreen)
                ?? listed.first else {
                throw MCLError(code: .staleRef, message: "No frontmost window available.")
            }
            window = chosen.handle
        } else {
            window = requestedWindow
        }
        let find = args["find"].map { FindQuery(text: $0["text"]?.stringValue, role: $0["role"]?.stringValue,
            withinRef: $0["within"]?.stringValue, limit: args["limit"]?.intValue ?? 5) }
        var crop: RectValue?
        if let box = image?["crop"]?.arrayValue?.compactMap(\.doubleValue), box.count == 4 {
            crop = RectValue(x: box[0], y: box[1], width: box[2], height: box[3])
        }
        let result = try await service.observer.observeWindow(windowHandle: window, surface: args["surface"]?.stringValue ?? "window",
            sinceReceipt: args["since"]?.stringValue, find: find, includeImage: image != nil, crop: crop,
            maxEdge: image?["maxEdge"]?.intValue, context: context)
        guard var metadata = result.structuredContent?.objectValue else { return result }
        if metadata["complete"] != .bool(true) { await service.input.recordIncompleteObservation(window: window, context: context) }
        if let receipt = metadata["receipt"]?.stringValue {
            do {
                let evidence = try await service.observer.lastObservationEvidence(for: receipt, context: context)
                try service.driver.register(evidence, context: context)
                metadata["inputReceipt"] = .bool(true)
            } catch { metadata["inputReceipt"] = .bool(false) }
        }
        var content = result.content
        if let receipt = metadata["receipt"]?.stringValue,
           case .text(let body)? = content.first {
            content[0] = .text("receipt=\(receipt) window=\(window)\n" + body)
        }
        return MCPCallResult(content: content, isError: result.isError, structuredContent: .object(metadata))
    }

    func executeAct(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        await session(context).input.executeAct(arguments: arguments, context: context)
    }
    func executeManage(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        let service = session(context)
        guard arguments["op"] == .string("window.list") else { return await service.input.executeManage(arguments: arguments, context: context) }
        do {
            let app = arguments["app"]?.stringValue
            func bundle(for token: String) throws -> String {
                if token.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil {
                    return token
                }
                guard token.hasPrefix("app_") else {
                    throw MCLError(code: .staleRef, message: "App token has no unique current process.")
                }
                let apps = try service.driver.readManagement(["op": .string("app.list")], context: context).arrayValue ?? []
                guard let bundle = apps.first(where: { $0["app"] == .string(token) })?["bundleId"]?.stringValue,
                      apps.filter({ $0["bundleId"] == .string(bundle) }).count == 1 else {
                    throw MCLError(code: .staleRef, message: "App token has no unique current process.")
                }
                return bundle
            }
            let scope = try app.map(bundle(for:))
            let rows = try await service.observer.listWindows(appBundleID: scope)
            try service.driver.registerListedWindows(rows, context: context)
            if let app, app.hasPrefix("app_"), try bundle(for: app) != scope {
                throw MCLError(code: .staleRef, message: "App identity changed.")
            }
            let summary = rows.isEmpty ? "(no windows)" : rows.map { row in
                let state = row.isMinimized ? "min" : (row.isOnScreen ? "on" : "off")
                let b = row.bounds
                let box = "(\(Int(b.x.rounded())),\(Int(b.y.rounded())),\(Int(b.width.rounded())),\(Int(b.height.rounded())))"
                let title = row.title.isEmpty ? "" : " \"\(row.title)\""
                return "\(row.handle) \(row.process.bundleID) \(state) \(box)\(title)"
            }.joined(separator: "\n")
            return .text(summary, structured: .object(["result": .array(rows.map { row in
                var fields: [String: JSONValue] = [
                    "window": .string(row.handle),
                    "bundleId": .string(row.process.bundleID),
                    "onScreen": .bool(row.isOnScreen),
                    "minimized": .bool(row.isMinimized),
                    "bounds": .array([row.bounds.x, row.bounds.y, row.bounds.width, row.bounds.height].map {
                        .int(Int64($0.rounded()))
                    }),
                ]
                if !row.title.isEmpty { fields["title"] = .string(row.title) }
                if let app { fields["app"] = .string(app) }
                return .object(fields)
            })]))
        } catch let error as MCLError { return .error(error) }
        catch { return .error(MCLError(code: .windowTargetUnverified, message: "Could not verify windows.")) }
    }
    func executeVerifyState(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        await session(context).input.executeVerifyState(arguments: arguments, context: context)
    }
    func executeWaitForUser(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        await session(context).input.executeWaitForUser(arguments: arguments, context: context)
    }
}
#endif
