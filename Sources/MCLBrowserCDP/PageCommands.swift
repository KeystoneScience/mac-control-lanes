import Foundation
import MCLContracts

extension CDPPolicyGuard {
    static let runtimeActions: Set<String> = ["Runtime.evaluate", "Runtime.callFunctionOn", "Runtime.releaseObject"]
    static let nodeActions: Set<String> = ["DOM.describeNode", "DOM.getBoxModel", "DOM.resolveNode", "DOM.focus", "DOM.scrollIntoViewIfNeeded"]
    static let guardedDocuments: Set<String> = runtimeActions.union(nodeActions).union([
        "Page.getFrameTree", "Page.captureScreenshot", "Accessibility.getFullAXTree", "Input.dispatchMouseEvent",
        "Input.dispatchKeyEvent", "Input.insertText", "Page.reload", "Page.getNavigationHistory", "Page.navigateToHistoryEntry"
    ])

    static func pageCommand(_ method: String, fields: inout CDPFields, role: CDPClientRole, provenance: TabProvenance, url: String) throws {
        let invalid = fault(.invalidRequest, "Unsupported page command parameters")
        guard guardedDocuments.contains(method) || ["DOM.enable", "Runtime.enable"].contains(method) else {
            throw fault(.permissionDenied, "Command is not in the page allowlist")
        }
        guard [.created, .createdPopup, .borrowed].contains(provenance) ||
                (provenance == .untouchedInitial && ["Accessibility.getFullAXTree", "Page.getFrameTree"].contains(method)) else {
            throw fault(.permissionDenied, "Page provenance does not permit this command")
        }
        if runtimeActions.contains(method) {
            guard [.created, .createdPopup].contains(provenance), permittedChildURL(url) else {
                throw fault(.permissionDenied, "Evaluation requires a created ordinary web page")
            }
        }
        if method.hasPrefix("Input.") || runtimeActions.contains(method) || ["Page.reload", "Page.navigateToHistoryEntry", "DOM.focus", "DOM.scrollIntoViewIfNeeded"].contains(method) {
            guard role == .operatorClient else { throw fault(.permissionDenied, "Observer cannot act on a page") }
        }
        if nodeActions.contains(method) {
            let allowed = method == "DOM.describeNode" ? ["backendNodeId", "depth", "pierce"] : ["backendNodeId"]
            guard Set(fields.keys).isSubset(of: allowed), positiveID(fields["backendNodeId"]),
                  fields["depth"].map({ $0 == .int(0) }) ?? true, fields["pierce"].map({ $0 == .bool(false) }) ?? true else { throw invalid }
            if method == "DOM.describeNode" { fields["depth"] = .int(0); fields["pierce"] = .bool(false) }
            return
        }
        switch method {
        case "Page.getFrameTree", "Page.getNavigationHistory", "DOM.enable", "Runtime.enable":
            guard fields.isEmpty else { throw invalid }
        case "Accessibility.getFullAXTree":
            guard Set(fields.keys).isSubset(of: ["frameId"]) else { throw invalid }
        case "Page.reload":
            guard Set(fields.keys).isSubset(of: ["ignoreCache", "loaderId"]), fields["ignoreCache"].map({ $0.boolValue != nil }) ?? true else { throw invalid }
        case "Page.navigateToHistoryEntry":
            guard Set(fields.keys) == ["entryId"], positiveID(fields["entryId"]) else { throw invalid }
        case "Page.captureScreenshot":
            let format = fields["format"] ?? .string("png")
            guard Set(fields.keys).isSubset(of: ["format", "quality", "fromSurface", "captureBeyondViewport", "clip"]),
                  format == .string("png") || format == .string("jpeg"),
                  fields["fromSurface"].map({ $0 == .bool(true) }) ?? true,
                  fields["captureBeyondViewport"].map({ $0 == .bool(false) }) ?? true else { throw invalid }
            if let quality = fields["quality"] {
                guard format == .string("jpeg"), case let .int(value) = quality, (1...100).contains(value) else { throw invalid }
            }
            if let clip = fields["clip"] {
                guard let rect = clip.objectValue, Set(rect.keys) == ["x", "y", "width", "height", "scale"],
                      coordinate(rect["x"]), coordinate(rect["y"]), let width = rect["width"]?.doubleValue, let height = rect["height"]?.doubleValue,
                      width > 0, height > 0, width <= 16_384, height <= 16_384,
                      let scale = rect["scale"]?.doubleValue, scale > 0, scale <= 1,
                      width * height * scale * scale <= 16_777_216 else { throw invalid }
            }
            fields["captureBeyondViewport"] = .bool(false)
        case "Input.dispatchMouseEvent":
            guard Set(fields.keys).isSubset(of: ["type", "x", "y", "button", "buttons", "clickCount"]),
                  let type = fields["type"]?.stringValue, ["mousePressed", "mouseReleased", "mouseMoved"].contains(type),
                  coordinate(fields["x"]), coordinate(fields["y"]),
                  fields["button"].map({ [.string("none"), .string("left")].contains($0) }) ?? true,
                  fields["buttons"].map({ [.int(0), .int(1)].contains($0) }) ?? true,
                  fields["clickCount"].map({ [.int(0), .int(1), .int(2)].contains($0) }) ?? true else { throw invalid }
        case "Input.insertText":
            guard Set(fields.keys) == ["text"], let text = fields["text"]?.stringValue, text.utf8.count <= 16_384 else { throw invalid }
        case "Input.dispatchKeyEvent":
            guard Set(fields.keys).isSubset(of: ["type", "key", "code", "modifiers", "windowsVirtualKeyCode", "nativeVirtualKeyCode"]),
                  let type = fields["type"]?.stringValue, ["keyDown", "rawKeyDown", "keyUp"].contains(type),
                  let key = fields["key"]?.stringValue, let virtualKey = safeKeys[key],
                  fields["code"].map({ $0 == .string(key == " " ? "Space" : key) }) ?? true,
                  fields["modifiers"].map({ $0 == .int(0) || $0 == .int(8) }) ?? true,
                  fields["windowsVirtualKeyCode"].map({ $0 == .int(virtualKey) }) ?? true,
                  fields["nativeVirtualKeyCode"].map({ $0 == .int(0) }) ?? true else { throw invalid }
        case "Runtime.evaluate", "Runtime.callFunctionOn":
            let evaluate = method == "Runtime.evaluate", source = evaluate ? "expression" : "functionDeclaration"
            var allowed: Set<String> = [source, "returnByValue", "awaitPromise", "userGesture", "silent"]
            if evaluate { allowed.formUnion(["timeout", "allowUnsafeEvalBlockedByCSP", "includeCommandLineAPI"]) }
            else { allowed.formUnion(["objectId", "arguments"]) }
            guard Set(fields.keys).isSubset(of: allowed), let code = fields[source]?.stringValue, !code.isEmpty, code.utf8.count <= 16_384,
                  fields["returnByValue"].map({ $0 == .bool(true) }) ?? true,
                  fields["awaitPromise"].map({ $0.boolValue != nil }) ?? true, fields["silent"].map({ $0.boolValue != nil }) ?? true,
                  ["userGesture", "allowUnsafeEvalBlockedByCSP", "includeCommandLineAPI"].allSatisfy({ fields[$0] == nil || fields[$0] == .bool(false) }) else { throw invalid }
            fields["returnByValue"] = .bool(true); fields["userGesture"] = .bool(false)
            if evaluate {
                guard fields["timeout"].map({ $0.doubleValue.map { (1...5_000).contains($0) } == true }) ?? true else { throw invalid }
                fields["timeout"] = fields["timeout"] ?? .int(2_000); fields["allowUnsafeEvalBlockedByCSP"] = .bool(false)
            } else if let args = fields["arguments"] {
                guard let arguments = args.arrayValue, arguments.count <= 64,
                      arguments.allSatisfy({ $0.objectValue.map { Set($0.keys) == ["value"] } == true }) else { throw invalid }
            }
        case "Runtime.releaseObject":
            guard Set(fields.keys) == ["objectId"], fields["objectId"]?.stringValue?.isEmpty == false else { throw invalid }
        default: throw invalid
        }
    }

    private static let safeKeys: [String: Int64] = ["Enter": 13, "Tab": 9, "Escape": 27, "Backspace": 8, "Delete": 46,
                                                    "ArrowLeft": 37, "ArrowUp": 38, "ArrowRight": 39, "ArrowDown": 40,
                                                    "Home": 36, "End": 35, " ": 32]

    static func positiveID(_ value: JSONValue?) -> Bool {
        guard case let .int(number) = value else { return false }
        return (1...Int64(Int32.max)).contains(number)
    }

    private static func coordinate(_ value: JSONValue?) -> Bool {
        guard let value = value?.doubleValue else { return false }
        return (0...1_000_000).contains(value)
    }
}
