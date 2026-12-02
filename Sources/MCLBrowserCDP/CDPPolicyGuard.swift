import Foundation
import MCLContracts

public enum CDPClientRole: Sendable { case observer, operatorClient }

public struct CDPTargetInfo: Sendable {
    public let targetID: String
    public let type: String
    public let url: String
    public let browserContextID: String?
    public let openerID: String?

    public init(targetID: String, type: String, url: String, browserContextID: String?, openerID: String? = nil) {
        self.targetID = targetID; self.type = type; self.url = url
        self.browserContextID = browserContextID; self.openerID = openerID
    }

    init?(_ fields: JSONValue?) {
        guard let fields, let target = fields["targetId"]?.stringValue, !target.isEmpty else { return nil }
        self.init(targetID: target, type: fields["type"]?.stringValue ?? "", url: fields["url"]?.stringValue ?? "", browserContextID: fields["browserContextId"]?.stringValue,
                  openerID: fields["openerId"]?.stringValue)
    }
}

public enum CDPPolicyGuard {
    static func permittedURL(_ text: String) -> Bool {
        if text == "about:blank" { return true }
        guard !text.contains("\\"), !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              let url = URLComponents(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return false }
        return true
    }

    static func permittedChildURL(_ text: String) -> Bool { text != "about:blank" && permittedURL(text) }

    struct Command {
        let method: String
        let params: CDPFields
    }
    static let cookieMethods = ["Storage.getCookies": "Network.getAllCookies", "Storage.setCookies": "Network.setCookies",
                                "Storage.clearCookies": "Network.clearBrowserCookies"]
    static let pageEvents: Set<String> = ["Page.loadEventFired", "Page.domContentEventFired", "Page.lifecycleEvent"]

    static func command(_ method: String, params: CDPFields, role: CDPClientRole, target: CDPTargetInfo,
                        provenance: TabProvenance, context: String, worker: HeadlessWorkerLease?) throws -> Command {
        guard !context.isEmpty, target.browserContextID == context,
              params["browserContextId"].map({ $0 == .string(context) }) ?? true else {
            throw fault(.foreignContextDenied, "Browser context is unknown or does not match")
        }
        guard target.type == "page", permittedURL(target.url) else { throw fault(.privilegedFrameDenied, "Page is not eligible") }
        guard params["targetId"].map({ $0 == .string(target.targetID) }) ?? true else { throw fault(.unauthorized, "Target belongs to another scope") }
        var fields = params
        fields.removeValue(forKey: "browserContextId")
        if let mapped = cookieMethods[method] {
            guard role == .operatorClient, worker?.isRunning == true else {
                throw fault(.permissionDenied, "Profile-wide cookie operations require an isolated worker")
            }
            if method == "Storage.setCookies" {
                guard Set(fields.keys) == ["cookies"], fields["cookies"]?.arrayValue != nil else { throw fault(.invalidRequest, "Invalid cookie parameters") }
            } else if !fields.isEmpty { throw fault(.invalidRequest, "Unexpected cookie parameters") }
            return Command(method: mapped, params: fields)
        }
        switch method {
        case "Page.getLayoutMetrics", "Page.enable", "Accessibility.enable":
            guard fields.isEmpty else { throw fault(.invalidRequest, "Unexpected page parameters") }
        case "Page.navigate":
            guard role == .operatorClient else { throw fault(.permissionDenied, "Observer cannot navigate") }
            guard Set(fields.keys) == ["url"], let url = fields["url"]?.stringValue, permittedURL(url) else {
                throw fault(.privilegedFrameDenied, "Invalid or privileged navigation")
            }
        default:
            try pageCommand(method, fields: &fields, role: role, provenance: provenance, url: target.url)
        }
        return Command(method: method, params: fields)
    }

    static func quarantine(child: String, parent: String, paused: Bool, transport: any CDPTransportProtocol) async {
        if paused { _ = try? await transport.send("Runtime.runIfWaitingForDebugger", params: [:], sessionId: child) }
        _ = try? await transport.send("Target.detachFromTarget", params: ["sessionId": .string(child)], sessionId: parent)
    }
}
