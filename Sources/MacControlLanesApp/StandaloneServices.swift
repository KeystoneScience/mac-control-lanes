import ApplicationServices
import Foundation
import MCLContracts

extension BrokerDependencies {
    static var standalone: Self {
        standalone(statusProbe: StandaloneServices.passiveReport)
    }

    static func standalone(statusProbe: @escaping @Sendable () -> SystemStatusReport) -> Self {
        let services = StandaloneServices(statusProbe: statusProbe)
        return Self(observer: services, input: services, browser: services, vm: services, router: services, toolExecutor: services)
    }
}

private struct StandaloneServices: DesktopObserverProtocol, DesktopInputProtocol, BrowserEngineProtocol, VMSupervisorProtocol,
                                  AppRouterProtocol, MCPToolExecutorProtocol {
    let statusProbe: @Sendable () -> SystemStatusReport
    private var unavailable: MCLError { MCLError(code: .setupRequired, message: "This engine has not been configured.") }

    func currentStatus() async -> SystemStatusReport { statusProbe() }

    static func passiveReport() -> SystemStatusReport {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let state: GUISessionState
        if session?["CGSSessionScreenIsLocked"] as? Bool == true { state = .locked }
        else if session?[kCGSessionOnConsoleKey as String] as? Bool == false { state = .inactive }
        else if session?[kCGSessionOnConsoleKey as String] as? Bool == true,
                session?[kCGSessionLoginDoneKey as String] as? Bool == true,
                session?["CGSSessionScreenIsLocked"] as? Bool == false { state = .active }
        else { state = .unknown }
        return SystemStatusReport(sessionState: state, permissions: PermissionSnapshot(
            accessibility: AXIsProcessTrusted() ? .granted : .denied,
            screenRecording: CGPreflightScreenCaptureAccess() ? .granted : .denied,
            eventSynthesis: CGPreflightPostEventAccess() ? .granted : .denied))
    }

    func listWindows(appBundleID: String?, all: Bool = false) async throws -> [WindowDescriptor] { throw unavailable }
    func observeWindow(windowHandle: String, surface: String, sinceReceipt: String?, find: FindQuery?, includeImage: Bool,
                       crop: RectValue?, maxEdge: Int?, context: SessionContext) async throws -> MCPCallResult { throw unavailable }
    func executeAct(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult { .error(unavailable) }
    func executeManage(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult { .error(unavailable) }
    func executeVerifyState(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult { .error(unavailable) }
    func executeWaitForUser(arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult { .error(unavailable) }
    func handleBrowserTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult { .error(unavailable) }
    func closeSession(clientID: String, explicit: Bool) async -> MCPCallResult { .error(unavailable) }
    func listVMs() async -> [VMStatusSnapshot] { [] }
    func status(id: String) async -> VMStatusSnapshot { VMStatusSnapshot(state: .notConfigured) }
    func start(id: String) async throws -> VMStatusSnapshot { throw unavailable }
    func stop(id: String, mode: String) async throws -> VMStatusSnapshot { throw unavailable }
    func route(bundleID: String, intent: DesktopIntent) -> AppRouteDecision {
        AppRouteDecision(bundleID: bundleID, intent: intent, preferredTiers: [], requiresExplicitSendApproval: false)
    }
    func isProtectedSurface(bundleID: String, role: String?, subrole: String?, windowTitle: String?) -> Bool { false }
    func supportedBundleIDs() -> [String] { [] }
    func listTools(context: SessionContext) async -> [MCPToolDefinition] {
        [MCPToolDefinition(name: "status", description: "Read local broker status without activating UI.",
                           inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false)]))]
    }
    func callTool(name: String, arguments: [String: JSONValue], context: SessionContext) async -> MCPCallResult {
        guard name == "status", arguments.isEmpty else { return .error(unavailable) }
        let report = statusProbe()
        return .text(report.sessionState.rawValue, structured: try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(report)))
    }
}
