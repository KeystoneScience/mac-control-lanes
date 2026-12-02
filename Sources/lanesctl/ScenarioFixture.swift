import Foundation
import MCLContracts
import MCLProtocol
import MCLSemantics

actor ScenarioFixture {
    private struct Observation {
        var revision: String
        var receipt: String
        var refs: Set<String>
        var scope: FixtureFields
    }
    private let engine = SemanticEngine()
    private let sessions: [String: SessionContext]
    private let events: FixtureFields
    private var backing: ScenarioBacking
    private var active: String?
    private var prepared = false
    private var observations: [String: Observation] = [:]
    private struct RevisionAlias { let revision: String, receipt: String; let scope: FixtureFields }
    private var history: [String: [RevisionAlias]] = [:]
    private var cursors: [String: [String: String]] = [:]
    var state: JSONValue { .object(backing.backend) }

    init(_ definition: JSONValue, lane: LaneKind) throws {
        guard definition["schema_version"] == .int(1), let family = definition["lane"]?.stringValue,
              ["desktop", "browser"].contains(family), let initial = definition["initial_state"]?.objectValue,
              let events = definition["events"]?.objectValue, let specs = definition["sessions"]?.objectValue, !specs.isEmpty else {
            throw fixtureError("Invalid benchmark scenario")
        }
        self.events = events; backing = try ScenarioBacking(initial)
        sessions = try specs.mapValues { spec in
            guard var fields = spec.objectValue else { throw fixtureError("Invalid fixture session") }
            fields["surface"] = fields["surface"] ?? .string("compact")
            let context = try WireJSON.decode(SessionContext.self, .object(fields))
            guard context.surface == .compact, context.laneKind == (family == "desktop" ? .desktop : .chrome),
                  lane == .unified || lane == context.laneKind else { throw fixtureError("Scenario lane mismatch") }
            return context
        }
        active = sessions.count == 1 ? sessions.keys.first : nil
    }

    func prepare(_ fields: FixtureFields) throws {
        try fields.only("id", "session", "events"); _ = try fields.string("id")
        let session = try fields.string("session")
        guard sessions[session] != nil, let ids = fields["events"]?.arrayValue else { throw fixtureError("Expected known session and events") }
        var next = backing
        for id in ids {
            guard let name = id.stringValue, let event = events[name] else { throw fixtureError("Unknown event") }
            try next.apply(event: event)
        }
        backing = next; active = session; prepared = true
    }

    func call(_ name: String, _ args: FixtureFields) async throws -> MCPCallResult {
        guard let session = active, let context = sessions[session] else { throw fixtureError("Prepare a fixture session first") }
        let aliases = prepared; prepared = false
        let command = try ScenarioCommand(name, args, prepared: aliases, context: context, target: backing.target)
        try SchemaValidator.validate(name: command.name, arguments: command.args, lane: context.laneKind)
        do {
            if let target = command.args["window"] ?? command.args["tab"], target != .string(backing.target) { throw fixtureError("Unknown fixture target", .staleRef) }
            switch command.name {
            case "observe", "browser_snapshot", "browser_find":
                if command.args["image"] != nil { return try await image(command, session: session) }
                if command.args["find"] != nil || command.name == "browser_find" { return try await find(command, context: context, session: session) }
                return try await observe(command.args, needsReceipt: name == "observe", context: context, session: session)
            case "act", "browser_act": return try await act(command, context: context, session: session)
            case "browser_close", "browser_tabs":
                guard command.name == "browser_close" || command.args["action"] == .string("list") else { throw fixtureError("Unsupported tab action", .unsupported) }
                let fields = try backing.tabs(session: session, closing: command.name == "browser_close")
                return MCPCallResult(content: [], structuredContent: .object(fields))
            default: throw fixtureError("Not implemented by this fixture", .unsupported)
            }
        } catch let refusal as MCLError {
            let guidance: [MCPContentBlock] = refusal.code == .foregroundDisallowed ? [] : [.text(refusal.message)]
            return MCPCallResult(content: guidance, isError: true, structuredContent: .object(["error": .string(refusal.code.rawValue),
                "outcome": .string(ActionOutcome.refusedBeforeDispatch.rawValue), "retryable": .bool(refusal.retryable), "dispatchCount": .int(0)]))
        }
    }

    private func snapshot(_ context: SessionContext, nodes: [SemanticNode]) -> SemanticSnapshot {
        SemanticSnapshot(laneAlias: context.laneID, targetHandle: backing.target, revision: backing.revision, generation: context.generation, nodes: nodes)
    }

    private func project(_ scope: FixtureFields, since: String?, context: SessionContext, session: String) async throws -> ProjectedView {
        let root = scope["root"]?.stringValue ?? (backing.tree[backing.target]?.role == "AXWindow" ? backing.target : nil)
        let nodes = try backing.tree.descendants(of: root, depth: scope["depth"]?.intValue)
        let budget = ProjectionBudget(maxRecords: scope["limit"]?.intValue ?? 40,
            listCollapseThreshold: nodes.count > 40 ? 1 : 12)
        let view = await engine.project(snapshot: snapshot(context, nodes: nodes), clientID: session, sinceReceipt: since, budget: budget)
        observations[session] = Observation(revision: backing.revision, receipt: view.receipt, refs: Set(view.nodes.map(\.ref)), scope: scope)
        var aliases = history[session] ?? []
        aliases.removeAll { $0.revision == backing.revision && $0.scope == scope }
        aliases.append(RevisionAlias(revision: backing.revision, receipt: view.receipt, scope: scope))
        history[session] = Array(aliases.suffix(8))
        return view
    }

    private func observe(_ args: FixtureFields, needsReceipt: Bool, context: SessionContext, session: String) async throws -> MCPCallResult {
        let scope = args.filter { ["depth", "root", "limit"].contains($0.key) }
        let since = args["since"]?.stringValue.map { alias in
            history[session]?.last(where: { $0.revision == alias && $0.scope == scope })?.receipt ?? alias
        }
        let view = try await project(scope, since: since, context: context, session: session)
        let state = backing.backend, nodes = view.nodes
        var facts: FixtureFields = ["revision": .string(backing.revision)]
        if needsReceipt { facts["receipt"] = .string(backing.revision) }
        if !scope.isEmpty || view.omittedCount > 0 { facts["records"] = .int(Int64(nodes.count)) }
        for key in ["selectedNote", "focusRef", "routeTier", "document", "field", "parent", "parentGeneration"] { facts[key] = state[key] }
        if let checklist = nodes.first(where: { $0.ref == "checklist" }) { facts["checklistRef"] = .string(checklist.ref) }
        if state["notes"] != nil, view.omittedCount > 0 { facts["collapsedRows"] = .int(Int64(backing.tree.nodes.filter { $0.role == "AXRow" }.count)) }
        if let fields = state["fields"]?.objectValue {
            facts["fieldRefs"] = .array(nodes.filter { fields[$0.ref] != nil }.map { .string($0.ref) })
            facts["saveRef"] = nodes.first(where: { $0.ref == "save" }).map { .string($0.ref) }
            if view.omittedCount > 0 { facts["collapsedOptions"] = .int(Int64(backing.tree.nodes.filter { $0.role == "checkbox" }.count)) }
        }
        if state["parent"] != nil { facts["visibleRefs"] = .array(nodes.filter { $0.visible && !$0.actions.isEmpty }.map { .string($0.ref) }) }
        if state["nodeCount"] != nil, view.omittedCount > 0 {
            facts["partial"] = .bool(true); facts["reason"] = .string("collapsed"); facts["cursor"] = .string("ax-outline-rest")
        }
        var text = view.compactText
        if view.mode == "full", let newline = text.firstIndex(of: "\n") {
            let prefix = "\(context.laneID) \(backing.revision)"
            if text[..<newline] == prefix || text[..<newline] == prefix + " full" { text.removeSubrange(...newline) }
        }
        if view.mode == "full", let first = nodes.first, text.hasPrefix(first.ref + " "),
           (nodes.count == 1 && facts["field"] == .string(first.ref)) || facts["parent"] == .string(first.ref) {
            text.removeFirst(first.ref.count + 1)
        }
        return .text(text, structured: .object(facts))
    }

    private func find(_ command: ScenarioCommand, context: SessionContext, session: String) async throws -> MCPCallResult {
        let args = command.args, fields = args["find"]?.objectValue ?? args
        if let at = command.at, at != backing.revision { throw fixtureError("Search revision changed", .staleRef) }
        let root = (fields["within"] ?? fields["root"])?.stringValue, cursor = command.cursor ?? args["cursor"]?.stringValue
        let query = FindQuery(text: (fields["text"] ?? fields["name"])?.stringValue, role: fields["role"]?.stringValue,
            withinRef: root, limit: args["limit"]?.intValue ?? 5, cursor: cursor.map { cursors[session]?[$0] ?? $0 })
        let found = await engine.find(snapshot: snapshot(context, nodes: backing.tree.nodes), query: query)
        let matches: [JSONValue] = found.matches.map { .object(["ref": .string($0.node.ref), "ancestorContext": .string(backing.tree.breadcrumb($0.node))]) }
        var facts: FixtureFields = ["revision": .string(backing.revision), "coverage": .string(found.coverage), "matches": .array(matches)]
        if command.name == "browser_find" {
            facts["records"] = .int(Int64(matches.count)); facts["fullTreeReturned"] = .bool(false)
        }
        if cursor != nil { facts["cursor"] = .null }
        facts["totalKnown"] = found.totalKnown.map { .int(Int64($0)) }
        if let next = found.cursor {
            let alias = command.name == "observe" ? "ax-\(root ?? "root")-next" : next
            cursors[session, default: [:]][alias] = next; facts["cursor"] = .string(alias)
        }
        if observations[session]?.revision != backing.revision { observations[session] = Observation(revision: backing.revision, receipt: "", refs: [], scope: [:]) }
        observations[session]?.refs.formUnion(found.matches.map(\.node.ref))
        return .text(searchSummary(found, query: query), structured: .object(facts))
    }

    private func searchSummary(_ found: FindResult, query: FindQuery) -> String {
        guard found.coverage == "complete" else { return found.compactText }
        guard let actions = found.matches.first?.node.actions else { return "No matches" }
        for match in found.matches {
            let node = match.node
            guard node.label == query.text, node.role == query.role, node.actions == actions, node.value == nil,
                  node.enabled, node.visible, !node.secure, !node.focused, !node.selected, node.checked == nil,
                  node.subrole == nil, node.extraState == nil else { return found.compactText }
        }
        return actions.isEmpty ? "Matches" : "Matches: " + WireJSON.text(.array(actions.map(JSONValue.string)))
    }

    private func act(_ command: ScenarioCommand, context: SessionContext, session: String) async throws -> MCPCallResult {
        let args = command.args, base = backing.revision, state = backing.backend
        guard let seen = observations[session], seen.revision == base,
              args["receipt"].map({ $0 == .string(base) || $0 == .string(seen.receipt) }) ?? true,
              command.expected.allSatisfy({ state[$0.key] == $0.value }) else { throw fixtureError("Observe before retrying", .staleRef) }
        var next = backing, delta: FixtureFields = [:]
        func edit(_ ref: String, _ value: JSONValue?) throws {
            guard seen.refs.contains(ref) else { throw fixtureError("Observe the target first", .staleRef) }
            try next.edit(ref: ref, value: value, delta: &delta)
        }
        let count: Int
        if command.name == "act" {
            let steps = args["steps"]?.arrayValue ?? [args["steps"] ?? .null]; count = steps.count
            for step in steps {
                let fields = step.objectValue ?? [:]
                switch fields["op"] {
                case .string("set_value"): try edit(fields.string("ref"), fields["value"])
                case .string("click"): try edit(fields.string("at"), nil)
                case .string("drag") where (state["routeTier"]?.fixtureInteger ?? 0) >= 3:
                    throw fixtureError("Foreground grant required", .foregroundDisallowed)
                default: throw fixtureError("Unsupported fixture step", .notApplicable)
                }
            }
        } else if args["action"] == .string("fill_form"), let fields = args["fields"]?.arrayValue {
            count = fields.count
            for field in fields { let item = field.objectValue ?? [:]; guard let value = item["value"] else { throw fixtureError("Unsupported field action", .notApplicable) }; try edit(item.string("ref"), value) }
        } else {
            count = 1
            switch args["action"] {
            case .string("type"): try edit(args.string("ref"), args["text"])
            case .string("click"): try edit(args.string("ref"), nil)
            default: throw fixtureError("Unsupported browser fixture action", .notApplicable)
            }
        }
        try next.advance(); backing = next
        let view = try await project(seen.scope, since: seen.receipt, context: context, session: session)
        var facts: FixtureFields = ["outcome": .string(ActionOutcome.verifiedEffect.rawValue), "effectCount": .int(Int64(count))]
        let steps = args["steps"]?.arrayValue ?? [args["steps"] ?? .null]
        let step = steps.first
        let echoedWrite = steps.count == 1 && step?["op"] == .string("set_value") && delta.count == 1 &&
            step?["ref"]?.stringValue.flatMap { delta[$0] } == step?["value"]
        if !delta.isEmpty && !echoedWrite && command.diff && (next.backend["notes"] != nil || next.backend["fields"] != nil) {
            facts["baseRevision"] = .string(base); facts["stepCount"] = .int(Int64(count)); facts["delta"] = .object(delta)
        }
        for key in ["parent", "parentGeneration", "field"] { facts[key] = next.backend[key] }
        let selectionChanged = next.backend["selectedNote"] != state["selectedNote"]
        if selectionChanged { facts["selectedNote"] = next.backend["selectedNote"] }
        if !delta.isEmpty { facts["target"] = next.backend["selectedNote"] }
        if args["action"] == .string("fill_form") { facts["operation"] = args["action"] }
        if args["ref"] == .string("save") {
            facts["saveCount"] = next.backend["saveCount"]
            if facts["delta"] == nil { facts["status"] = delta["status"] ?? delta["save-status"] }
        }
        var content: [MCPContentBlock] = []
        if command.diff && (selectionChanged || view.mode == "reset") {
            var text = view.compactText
            let header = "\(context.laneID) \(base)>\(backing.revision)\n"
            if view.mode == "diff", args["receipt"] == .string(base), text.hasPrefix(header) { text.removeFirst(header.count) }
            content.append(.text(text))
        }
        if command.name == "act" || facts["baseRevision"] != nil || !content.isEmpty { facts["revision"] = .string(backing.revision) }
        return MCPCallResult(content: content, structuredContent: .object(facts))
    }

    private func image(_ command: ScenarioCommand, session: String) async throws -> MCPCallResult {
        let name = try backing.backend.string("activeImage")
        guard let definition = backing.images[name] else { throw fixtureError("No image available", .notApplicable) }
        let raster = try ScenarioRaster(definition)
        let rect: RectValue?
        if let crop = command.args["image"]?["crop"]?.arrayValue {
            let coords = crop.compactMap(\.doubleValue)
            guard coords.count == 4, coords[2] == Double(raster.width), coords[3] == Double(raster.height) else { throw fixtureError("No raster for that crop", .notApplicable) }
            rect = RectValue(x: coords[0], y: coords[1], width: coords[2], height: coords[3])
        } else { rect = nil }
        if let root = command.imageRoot { guard let node = backing.tree[root], node.bounds == rect else { throw fixtureError("Unknown image region", .staleRef) } }
        let payload = ImagePayload(imageID: name, sha256: "", mimeType: "image/png", width: raster.width, height: raster.height, cropOrigin: rect, dataBase64: raster.encoded)
        let delivered = await engine.deduplicateImage(clientID: session, targetHandle: backing.target, payload: payload, canonicalPixels: raster.pixels)
        var facts: FixtureFields = ["revision": .string(backing.revision), "imageID": .string(delivered.imageID), "sha256": .string(delivered.sha256),
            "width": .int(Int64(delivered.width)), "height": .int(Int64(delivered.height)), "sameImage": .bool(delivered.sameImage)]
        facts["cropOrigin"] = try rect.map(WireJSON.value)
        var content: [MCPContentBlock] = []
        if let data = delivered.dataBase64 { content.append(.image(dataBase64: data, mimeType: delivered.mimeType)) }
        return MCPCallResult(content: content, structuredContent: .object(facts))
    }
}
