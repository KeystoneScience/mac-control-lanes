import MCLContracts

struct ScenarioCommand {
    var name: String
    var args: FixtureFields
    var expected: FixtureFields = [:]
    var cursor: String?
    var at: String?
    var imageRoot: String?
    var diff = true

    init(_ name: String, _ args: FixtureFields, prepared: Bool, context: SessionContext, target: String) throws {
        self.name = name; self.args = args
        guard prepared else { return }
        if name == "browser_act", let op = args["op"] {
            guard args["action"] == nil else { throw fixtureError("Ambiguous browser action") }
            self.args.removeValue(forKey: "op"); self.args["action"] = op; return
        }
        guard ["view", "find", "image"].contains(name) || (name == "act" && args["lane"] != nil) else { return }
        guard args["lane"] == .string(context.laneID) else { throw fixtureError("Wrong fixture lane") }
        if args["at"] != nil { at = try args.string("at") }
        var normalized: FixtureFields = ["window": .string(target)]
        switch name {
        case "view":
            try args.only("lane", "since"); normalized["since"] = args["since"]
        case "find":
            try args.only("lane", "at", "query", "role", "root", "k", "cursor")
            var query: FixtureFields = [:]; query["text"] = args["query"]; query["role"] = args["role"]; query["within"] = args["root"]
            normalized["find"] = .object(query); normalized["limit"] = args["k"]
            if args["cursor"] != nil { cursor = try args.string("cursor") }
        case "image":
            try args.only("lane", "root", "roi", "at"); imageRoot = try args.string("root")
            guard let roi = args["roi"]?.objectValue else { throw fixtureError("Missing crop") }
            try roi.only("x", "y", "width", "height")
            normalized["image"] = .object(["crop": .array(["x", "y", "width", "height"].map { roi[$0] ?? .null })])
        case "act":
            try args.only("lane", "at", "id", "steps", "expect", "diff", "allow_foreground")
            guard let at, let steps = args["steps"]?.arrayValue else { throw fixtureError("Missing receipt or steps") }
            if let flag = args["allow_foreground"], flag != .bool(false) { throw fixtureError("No fixture foreground grant", .foregroundDisallowed) }
            if let flag = args["diff"] { guard case .bool(let enabled) = flag else { throw fixtureError("Invalid diff flag") }; diff = enabled }
            if let expect = args["expect"] {
                guard let fields = expect.objectValue else { throw fixtureError("Invalid precondition") }
                try fields.only("selectedNote", "focusRef"); for key in fields.keys { _ = try fields.string(key) }; expected = fields
            }
            normalized = ["receipt": .string(at), "steps": .array(try steps.map(Self.nativeStep))]; normalized["requestID"] = args["id"]
        default: break
        }
        self.name = name == "act" ? "act" : "observe"; self.args = normalized
    }

    private static func nativeStep(_ step: JSONValue) throws -> JSONValue {
        guard var fields = step.objectValue else { throw fixtureError("Expected step object") }
        switch fields["op"] {
        case .string("set"): fields["op"] = .string("set_value")
        case .string("click") where fields["ref"] != nil, .string("drag") where fields["ref"] != nil:
            let destination = fields["op"] == .string("click") ? "at" : "from"
            _ = try fields.string("ref")
            guard fields[destination] == nil else { throw fixtureError("Ambiguous step target") }
            fields[destination] = fields.removeValue(forKey: "ref")
        default: break
        }
        return .object(fields)
    }
}
