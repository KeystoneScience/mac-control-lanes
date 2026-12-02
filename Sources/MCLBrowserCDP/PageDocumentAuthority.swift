import Foundation
import MCLContracts

struct PageDocument: Equatable {
    let frameID: String
    let loaderID: String
    let url: String
    let origin: URLComponents?

    static func origin(_ text: String) -> URLComponents? {
        guard CDPPolicyGuard.permittedChildURL(text), var value = URLComponents(string: text) else { return nil }
        value.scheme = value.scheme?.lowercased(); value.host = value.host?.lowercased()
        if (value.scheme == "https" && value.port == 443) || (value.scheme == "http" && value.port == 80) { value.port = nil }
        value.path = ""; value.fragment = nil; value.query = nil
        return value
    }

    init(_ reply: CDPFields) throws {
        guard let tree = reply["frameTree"], let frame = tree["frame"], frame["parentId"] == nil,
              tree["childFrames"].map({ $0 == .array([]) }) ?? true,
              let id = frame["id"]?.stringValue, !id.isEmpty, let loader = frame["loaderId"]?.stringValue, !loader.isEmpty,
              let url = frame["url"]?.stringValue, CDPPolicyGuard.permittedURL(url), frame["unreachableUrl"] == nil else {
            throw fault(.privilegedFrameDenied, "An ordinary, single-frame document is not proven")
        }
        let origin = Self.origin(url)
        let securityOrigin = frame["securityOrigin"]?.stringValue
        guard (url == "about:blank" && ["", "://", "null"].contains(securityOrigin ?? "")) ||
                (origin != nil && securityOrigin.flatMap(Self.origin) == origin) else {
            throw fault(.privilegedFrameDenied, "Document security origin is unknown or not ordinary")
        }
        self.frameID = id; self.loaderID = loader; self.url = url; self.origin = origin
    }
}

struct PageDocumentAuthority {
    struct Realm: Equatable {
        let frameID: String
        let origin: URLComponents
        let numericID: JSONValue
        let uniqueID: String
    }
    var document: PageDocument?
    var revision = UUID()
    var realm: Realm?
    var childIDs: Set<String> = []
    var nodes: Set<JSONValue> = []
    var objects: Set<String> = []

    mutating func invalidate() {
        invalidateWitnesses(); document = nil; realm = nil
    }

    private mutating func invalidateWitnesses() { revision = UUID(); nodes.removeAll(); objects.removeAll() }

    mutating func observe(_ event: CDPEvent, targetID: String) {
        switch event.method {
        case "Runtime.executionContextCreated":
            guard let context = event.params["context"], let aux = context["auxData"], aux["isDefault"] == .bool(true),
                  aux["type"] == .string("default"), let frameID = aux["frameId"]?.stringValue,
                  frameID == targetID || frameID == document?.frameID,
                  let origin = context["origin"]?.stringValue.flatMap(PageDocument.origin),
                  let numericID = context["id"], CDPPolicyGuard.positiveID(numericID),
                  let uniqueID = context["uniqueId"]?.stringValue, !uniqueID.isEmpty else { return }
            let next = Realm(frameID: frameID, origin: origin, numericID: numericID, uniqueID: uniqueID)
            if realm != nil, realm != next { invalidate() }
            realm = next
        case "Runtime.executionContextDestroyed":
            if let realm, event.params["executionContextUniqueId"] == .string(realm.uniqueID) || event.params["executionContextId"] == realm.numericID { invalidate() }
        case "Runtime.executionContextsCleared": invalidate()
        case "DOM.documentUpdated", "Page.navigatedWithinDocument": invalidateWitnesses()
        case "Page.frameAttached":
            if let id = event.params["frameId"]?.stringValue { childIDs.insert(id); invalidateWitnesses() }
        case "Page.frameDetached":
            if event.params["reason"] == .string("remove"), let id = event.params["frameId"]?.stringValue { childIDs.remove(id) }
            invalidateWitnesses()
        case "Page.frameNavigated":
            if event.params["frame"]?["parentId"] == nil { invalidate() }
            else if let id = event.params["frame"]?["id"]?.stringValue { childIDs.insert(id); invalidateWitnesses() }
        case "Target.attachedToTarget":
            let info = event.params["targetInfo"]
            if !["service_worker", "shared_worker", "worker"].contains(info?["type"]?.stringValue ?? "") {
                childIDs.insert(info?["targetId"]?.stringValue ?? ""); invalidateWitnesses()
            }
        default: break
        }
    }

    func validated(_ command: CDPPolicyGuard.Command, document: PageDocument) throws -> CDPFields {
        let method = command.method
        var fields = command.params
        guard childIDs.isEmpty, document.origin != nil || ["Page.getFrameTree", "Page.navigate", "Page.getNavigationHistory", "Page.navigateToHistoryEntry"].contains(method) else {
            throw fault(.privilegedFrameDenied, "Command requires an ordinary single-frame page")
        }
        if let frame = fields["frameId"], frame != .string(document.frameID) { throw fault(.privilegedFrameDenied, "Foreign frame selector") }
        if method == "Page.reload" {
            guard fields["loaderId"].map({ $0 == .string(document.loaderID) }) ?? true else { throw fault(.staleRef, "Loader no longer matches") }
            fields["loaderId"] = .string(document.loaderID)
        }
        if method == "Accessibility.getFullAXTree" { fields["frameId"] = .string(document.frameID) }
        if CDPPolicyGuard.nodeActions.contains(method) {
            guard let node = fields["backendNodeId"], nodes.contains(node) else { throw fault(.staleRef, "Node was not observed in this document") }
        }
        if CDPPolicyGuard.runtimeActions.contains(method) || method == "DOM.resolveNode" {
            guard let realm, realm.frameID == document.frameID, realm.origin == document.origin else { throw fault(.securityUnverified, "No authenticated main-world context") }
            if let object = fields["objectId"] {
                guard let id = object.stringValue, objects.contains(id) else { throw fault(.staleRef, "Object was not resolved in this document") }
                if method == "Runtime.callFunctionOn", let function = fields["functionDeclaration"]?.stringValue {
                    fields["objectId"] = nil; fields["uniqueContextId"] = .string(realm.uniqueID)
                    fields["arguments"] = .array([.object(["objectId": .string(id)])] + (fields["arguments"]?.arrayValue ?? []))
                    fields["functionDeclaration"] = .string("function(node,...args){return Reflect.apply((\n\(function)\n),node,args)}")
                }
            } else if method == "DOM.resolveNode" {
                guard objects.count < 4096 else { throw fault(.busy, "Too many outstanding DOM objects") }
                fields["executionContextId"] = realm.numericID
            }
            else { fields["uniqueContextId"] = .string(realm.uniqueID) }
        }
        return fields
    }

    mutating func recordReply(_ reply: CDPFields, for method: String, params: CDPFields, document: PageDocument) throws -> CDPFields {
        switch method {
        case "Accessibility.getFullAXTree":
            guard let tree = reply["nodes"]?.arrayValue, tree.count <= 100_000,
                  tree.allSatisfy({ $0["frameId"].map { $0 == .string(document.frameID) } ?? true }) else { throw fault(.privilegedFrameDenied, "Unproven AX frame") }
            nodes = Set(tree.compactMap { $0["backendDOMNodeId"] }.filter(CDPPolicyGuard.positiveID))
        case "DOM.resolveNode":
            guard objects.count < 4096, let object = reply["object"], object["subtype"] == .string("node"),
                  let id = object["objectId"]?.stringValue, !id.isEmpty else { throw fault(.securityUnverified, "No resolved DOM node") }
            objects.insert(id)
        case "DOM.describeNode":
            guard let node = reply["node"]?.objectValue, node["backendNodeId"] == params["backendNodeId"],
                  node["frameId"].map({ $0 == .string(document.frameID) }) ?? true,
                  ["contentDocument", "importedDocument", "templateContent", "shadowRoots", "children"].allSatisfy({ node[$0] == nil || node[$0] == .array([]) }) else {
                throw fault(.privilegedFrameDenied, "DOM description is not confined to the witnessed node")
            }
            return ["node": .object(node.filter { ["nodeId", "backendNodeId", "nodeType", "nodeName", "localName", "nodeValue", "attributes", "frameId"].contains($0.key) })]
        case "Runtime.releaseObject": if let id = params["objectId"]?.stringValue { objects.remove(id) }
        case "Runtime.evaluate", "Runtime.callFunctionOn":
            guard reply["exceptionDetails"] == nil, let value = reply["result"]?.objectValue, value["objectId"] == nil,
                  try JSONEncoder().encode(value).count <= 16_384 else { throw fault(.unsupported, "No bounded by-value result") }
            return ["result": .object(value.filter { ["type", "subtype", "value", "unserializableValue"].contains($0.key) })]
        case "Page.getNavigationHistory": _ = try Self.checkedHistory(reply)
        default: break
        }
        return reply
    }

    static func checkedHistory(_ reply: CDPFields) throws -> [JSONValue] {
        guard let entries = reply["entries"]?.arrayValue, !entries.isEmpty, entries.allSatisfy({ entry in
            CDPPolicyGuard.positiveID(entry["id"]) && entry["url"]?.stringValue.map(CDPPolicyGuard.permittedURL) == true &&
                (entry["userTypedURL"].map { $0 == .string("") || $0.stringValue.map(CDPPolicyGuard.permittedURL) == true } ?? true)
        }) else { throw fault(.privilegedFrameDenied, "History contains an ineligible or unknown destination") }
        return entries
    }
}
