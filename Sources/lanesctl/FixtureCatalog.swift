#if MCL_LANESCTL_SHARED_PROTOCOL
import MCLProtocol
typealias FixtureCatalog = CompactCatalog
#else
import MCLContracts

enum FixtureCatalog {
    static let instructions = "Use only handles from this lane. Observe before acting; pass the receipt with desktop steps. Batches stop on uncertainty: inspect the result, never replay. Foreground requires a human grant."

    static func desktopTools() -> [MCPToolDefinition] { desktop }
    static func browserTools() -> [MCPToolDefinition] { browser }
    static func unifiedTools() -> [MCPToolDefinition] { desktop + browser }

    static func tools(for lane: LaneKind) -> [MCPToolDefinition] {
        switch lane {
        case .desktop, .vm, .remote: desktop
        case .chrome: browser
        case .chromeHeadless: browser.filter { $0.name != "chrome_profile_auth_status" }
        case .unified: unifiedTools()
        }
    }

    private static let text = type("string"), integer = type("integer"), flag = type("boolean")
    private static let scalar = types("string boolean number")
    private static let point = JSONValue.object(["type": strings("string array"), "items": integer, "minItems": .int(2), "maxItems": .int(2)])
    private static func strings(_ words: String) -> JSONValue {
        .array(words.split(separator: " ").map { .string(String($0)) })
    }
    private static func type(_ name: String) -> JSONValue { .object(["type": .string(name)]) }
    private static func types(_ names: String) -> JSONValue { .object(["type": strings(names)]) }
    private static func choices(_ names: String) -> JSONValue { .object(["enum": strings(names)]) }
    private static func array(_ items: JSONValue, _ range: ClosedRange<Int>? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("array"), "items": items]
        if let range {
            schema["minItems"] = .int(Int64(range.lowerBound)); schema["maxItems"] = .int(Int64(range.upperBound))
        }
        return .object(schema)
    }
    private static func object(_ fields: [String: JSONValue], _ required: String = "") -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("object"), "additionalProperties": .bool(false)]
        if !fields.isEmpty { schema["properties"] = .object(fields) }
        if !required.isEmpty { schema["required"] = strings(required) }
        return .object(schema)
    }
    private static func tool(_ name: String, _ note: String, _ fields: [String: JSONValue], _ required: String = "") -> MCPToolDefinition {
        .init(name: name, description: note, inputSchema: object(fields, required))
    }

    private static let step = object([
        "op": choices("click type press set_value scroll drag menu ax select_text hover"), "at": point,
        "ref": text, "text": text, "value": scalar, "chord": text, "dir": choices("up down left right"),
        "from": point, "to": point, "path": array(text), "name": text, "count": integer, "ticks": integer,
        "button": choices("left right middle"), "mode": choices("insert replace"), "prefix": text, "suffix": text,
        "edge": choices("select before after")
    ], "op")

    private static let act: MCPToolDefinition = {
        let ref = JSONValue.object(["$ref": .string("#/$defs/step")])
        var schema = object(["receipt": text, "requestID": text, "foregroundGrant": text,
            "steps": .object(["oneOf": .array([ref, array(ref, 1...MCLConstants.maxBatchSteps)])])], "receipt steps").objectValue!
        schema["$defs"] = .object(["step": step])
        return .init(name: "act", description: "Apply one step or a batch to an observed window.", inputSchema: .object(schema))
    }()

    private static let desktop: [MCPToolDefinition] = [
        tool("observe", "Read one window without activation.", ["window": text, "surface": choices("window dialog menu"),
            "since": text, "limit": integer, "find": object(["text": text, "role": text, "within": text]),
            "image": object(["crop": array(integer), "maxEdge": integer])], "window"),
        act,
        tool("manage", "Manage apps, windows, Spaces or opt-in clipboard.", [
            "op": choices("app.list app.launch app.quit window.list window.geometry window.close window.minimize window.restore window.zoom window.focus window.place space.list clipboard.read clipboard.write"),
            "app": text, "window": text, "space": text, "text": text, "requestID": text, "foregroundGrant": text,
            "geometry": object(["x": integer, "y": integer, "width": integer, "height": integer])], "op"),
        tool("status", "Report permissions and lane readiness.", [:]),
        tool("verify_state", "Check stable window postconditions.", ["window": text, "timeoutMs": integer,
            "expect": object(["windowExists": flag, "bounds": array(integer), "elements": array(object([
                "match": object(["id": text, "role": text, "label": text]), "exists": flag, "enabled": flag,
                "selected": flag, "value": scalar], "match"))])], "window expect"),
        tool("wait_for_user", "Wait for a condition or resume by cursor.", ["resume": text, "timeoutSec": integer,
            "until": object(["kind": choices("idle window_closed app_frontmost permission_granted"), "window": text,
                "idleSec": integer, "bundleId": text, "permission": choices("accessibility screenRecording eventSynthesis")], "kind")])
    ]

    private static let browser: [MCPToolDefinition] = [
        tool("browser_tabs", "Manage lane tabs without activation.", ["action": choices("list new select close"),
            "tab": text, "url": text], "action"),
        tool("browser_navigate", "Open a web URL or navigate history.", ["tab": text, "url": text,
            "action": choices("back forward reload")]),
        tool("browser_snapshot", "Read a bounded tree or diff.", ["tab": text, "root": text, "depth": integer,
            "since": text, "cursor": text]),
        tool("browser_find", "Find matching nodes.", ["tab": text, "text": text, "role": text, "name": text,
            "root": text, "limit": integer, "cursor": text]),
        tool("browser_act", "Act on observed page refs.", ["tab": text,
            "action": choices("click type press select check hover fill_form"), "ref": text, "text": text,
            "key": text, "value": text, "checked": flag, "fields": array(object(["ref": text, "value": text,
                "action": choices("type select check"), "checked": flag], "ref"), 1...8)], "action"),
        tool("browser_evaluate", "Evaluate in an authorized page.", ["tab": text, "expression": text, "timeout_ms": integer], "expression"),
        tool("browser_screenshot", "Capture viewport or ref.", ["tab": text, "ref": text, "force": flag]),
        tool("browser_close", "Release this browser session.", [:]),
        tool("chrome_profile_auth_status", "Check offline profile metadata, not live login.", ["site": text,
            "profiles": array(text)], "site")
    ]
}
#endif
