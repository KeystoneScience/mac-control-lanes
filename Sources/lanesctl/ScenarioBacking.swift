import Foundation
import MCLContracts

typealias FixtureFields = [String: JSONValue]

extension JSONValue {
    var fixtureInteger: Int? {
        switch self {
        case .int(let number): Int(exactly: number)
        case .double(let number): Int(exactly: number)
        default: nil
        }
    }
}

func fixtureError(_ message: String, _ code: MCLErrorCode = .invalidRequest) -> MCLError {
    MCLError(code: code, message: message, retryable: code == .staleRef)
}

extension Dictionary where Key == String, Value == JSONValue {
    func only(_ allowed: String...) throws {
        guard keys.allSatisfy(allowed.contains) else { throw fixtureError("Unexpected fixture argument") }
    }

    func string(_ key: String) throws -> String {
        guard let value = self[key]?.stringValue, !value.isEmpty else { throw fixtureError("Missing or invalid \(key)") }
        return value
    }

    mutating func increment(_ key: String, by amount: Int = 1) throws {
        guard let old = self[key]?.fixtureInteger, old >= 0, old <= Int.max - amount else { throw fixtureError("Invalid counter \(key)") }
        self[key] = .int(Int64(old + amount))
    }
}

private extension JSONValue {
    func substituting(_ index: String) -> Self {
        switch self {
        case .string(let text): .string(text.replacingOccurrences(of: "{i}", with: index))
        case .array(let items): .array(items.map { $0.substituting(index) })
        case .object(let fields): .object(fields.mapValues { $0.substituting(index) })
        default: self
        }
    }
}

private extension SemanticNode {
    func changing(_ fields: FixtureFields) throws -> Self {
        let original = try WireJSON.value(self).objectValue ?? [:]
        return try WireJSON.decode(Self.self, .object(original.merging(fields) { _, new in new }))
    }
}

struct ScenarioTree {
    private(set) var nodes: [SemanticNode] = []
    private var indices: [String: Int] = [:]

    init(_ entries: [JSONValue]) throws {
        let defaults: FixtureFields = ["focused": .bool(false), "selected": .bool(false), "enabled": .bool(true),
            "secure": .bool(false), "visible": .bool(true), "actions": .array([])]
        var size = 0
        for entry in entries {
            let repeated = entry["repeat"] != nil, recipe = repeated ? entry["node"] : entry
            let start = (entry["start"] ?? .int(1)).fixtureInteger ?? 0, count = repeated ? entry["repeat"]?.fixtureInteger ?? 0 : 1
            guard let recipe, recipe.objectValue != nil, (1...10_000).contains(count), start >= 1, start <= Int.max - count,
                  nodes.count <= 10_000 - count else { throw fixtureError("Invalid node recipe") }
            size += try WireJSON.data(recipe).count * count
            guard size <= 16 * 1024 * 1024 else { throw fixtureError("Expanded fixture is too large") }
            for offset in 0..<count {
                let fields = (repeated ? recipe.substituting(String(start + offset)) : recipe).objectValue ?? [:]
                let node = try WireJSON.decode(SemanticNode.self, .object(defaults.merging(fields) { _, new in new }))
                guard !node.ref.isEmpty, indices[node.ref] == nil, node.parentRef.map({ indices[$0] != nil }) ?? true else {
                    throw fixtureError("Invalid fixture node identity or parent")
                }
                indices[node.ref] = nodes.count; nodes.append(node)
            }
        }
    }

    subscript(ref: String) -> SemanticNode? { indices[ref].map { nodes[$0] } }

    mutating func update(_ ref: String, _ fields: FixtureFields) throws {
        guard let index = indices[ref] else { throw fixtureError("Unknown node", .staleRef) }
        let node = try nodes[index].changing(fields)
        if ref != node.ref {
            guard indices[node.ref] == nil, !nodes.contains(where: { $0.parentRef == ref }) else { throw fixtureError("Invalid field rebind") }
            indices.removeValue(forKey: ref); indices[node.ref] = index
        }
        nodes[index] = node
    }

    func descendants(of root: String?, depth: Int?) throws -> [SemanticNode] {
        if let root, self[root] == nil { throw fixtureError("Unknown observation root", .staleRef) }
        if root == nil, depth == nil { return nodes }
        var levels = [String: Int](), result: [SemanticNode] = []
        if let root { levels[root] = 0 }
        for node in nodes {
            guard let parent = node.parentRef else {
                if root == nil { levels[node.ref] = 0; result.append(node) }; continue
            }
            guard let level = levels[parent], level < depth ?? Int.max else { continue }
            levels[node.ref] = level + 1
            result.append(try parent == root ? node.changing(["parentRef": .null]) : node)
        }
        return result
    }

    func breadcrumb(_ node: SemanticNode) -> String {
        var labels: [String] = [], parent = node.parentRef
        while let ref = parent, let ancestor = self[ref] {
            if ancestor.role != "AXWindow", !ancestor.secure, let label = ancestor.label, !label.isEmpty { labels.append(label) }
            parent = ancestor.parentRef
        }
        return labels.reversed().joined(separator: " > ")
    }
}

struct ScenarioBacking {
    var backend: FixtureFields
    var tree: ScenarioTree
    private var version: Int
    var revision: String { "r\(version)" }
    let target: String
    let images: FixtureFields
    private var attachedFrame: String?

    init(_ initial: FixtureFields) throws {
        guard let backend = initial["backend"]?.objectValue, let entries = initial["nodes"]?.arrayValue,
              let raw = initial["revision"]?.stringValue, raw.first == "r", let number = Int(raw.dropFirst()),
              number > 0, number < Int.max, raw == "r\(number)" else { throw fixtureError("Invalid initial benchmark state") }
        self.backend = backend; tree = try ScenarioTree(entries); version = number
        target = try initial.string("target"); images = initial["images"]?.objectValue ?? [:]
    }

    mutating func advance() throws {
        guard version < Int.max else { throw fixtureError("Revision overflow") }; version += 1
    }

    private mutating func selectNote(_ ref: String) throws {
        guard let prior = backend["selectedNote"]?.stringValue, let note = backend["notes"]?[ref], let body = note["body"] else { throw fixtureError("Unknown note", .staleRef) }
        try tree.update(prior, ["selected": .bool(false)]); try tree.update(ref, ["selected": .bool(true)])
        try tree.update("body", ["value": body]); backend["selectedNote"] = .string(ref)
    }

    mutating func apply(event: JSONValue) throws {
        guard let kind = event["kind"]?.stringValue, let args = event["arguments"]?.objectValue else { throw fixtureError("Malformed event") }
        if let to = args["revision"] { try advance(); guard to == .string(revision) else { throw fixtureError("Unexpected event revision") } }
        switch kind {
        case "select_note": try selectNote(args.string("note"))
        case "navigate":
            let doc = try args.string("document"), field = try args.string("field"), type = try args.string("navigation")
            guard ["same_document", "cross_document"].contains(type), (backend["document"] == .string(doc)) == (type == "same_document"),
                  let value = backend["documents"]?[doc]?[field] else { throw fixtureError("Invalid navigation binding") }
            try tree.update(backend.string("field"), ["ref": .string(field), "value": value]); backend["field"] = .string(field)
            backend["document"] = .string(doc); backend["url"] = .string(try args.string("url"))
        case "show_warning":
            let name = try args.string("image"); guard images[name] != nil else { throw fixtureError("Unknown fixture image") }
            backend["activeImage"] = .string(name); backend["warningVisible"] = .bool(true)
        case "attach_oopif", "detach_oopif":
            let frame = try args.string("frame"), attach = kind == "attach_oopif"
            guard backend["parentAttached"] == .bool(true), args["parent"] == backend["parent"],
                  attach ? attachedFrame == nil : attachedFrame == frame else { throw fixtureError("Invalid child frame lifecycle") }
            attachedFrame = attach ? frame : nil; backend["childAttached"] = .bool(attach)
            if !attach { try backend.increment("childDetachCount") }
        default: throw fixtureError("Unknown fixture event")
        }
    }

    mutating func edit(ref: String, value: JSONValue?, delta: inout FixtureFields) throws {
        guard let node = tree[ref] else { throw fixtureError("Unknown ref", .staleRef) }
        guard node.enabled, node.visible, !node.secure else { throw fixtureError("Protected fixture node", .protectedSurface) }
        if var notes = backend["notes"]?.objectValue {
            let selected = try backend.string("selectedNote")
            guard var note = notes[selected]?.objectValue else { throw fixtureError("No selected note") }
            if let value, let text = value.stringValue, ref == "body" {
                let title = JSONValue.string(String(text.prefix { $0 != "\n" }))
                if title != note["title"] { delta[selected + ":title"] = title; try tree.update(selected, ["label": title]) }
                note["title"] = title; note["body"] = value; delta[ref] = value
            } else if value == nil, ref == "checklist" {
                try note.increment("checklists"); delta[ref + ":insertions"] = note["checklists"]
                try tree.update(ref, ["value": .string(WireJSON.text(note["checklists"] ?? .null))])
            } else if value == nil, notes[ref] != nil { try selectNote(ref); return }
            else { throw fixtureError("Unsupported note edit", .notApplicable) }
            notes[selected] = .object(note); backend["notes"] = .object(notes); try backend.increment("editCount")
        } else if var documents = backend["documents"]?.objectValue {
            let doc = try backend.string("document")
            guard let value, backend["field"] == .string(ref), var fields = documents[doc]?.objectValue, fields[ref] != nil else { throw fixtureError("Inactive field", .staleRef) }
            fields[ref] = value; documents[doc] = .object(fields); backend["documents"] = .object(documents); try backend.increment("writeCount")
        } else if var fields = backend["fields"]?.objectValue, let value, fields[ref] != nil {
            fields[ref] = value; backend["fields"] = .object(fields); delta[ref] = value; try backend.increment("fieldWrites")
        } else if backend["nickname"] != nil, ref == "nickname", let value { backend["nickname"] = value }
        else if ref == "save", value == nil, backend["saveCount"] != nil {
            try backend.increment("saveCount")
            if let fields = backend["fields"] { backend["savedFields"] = fields; backend["status"] = .string("Saved") }
            if let nickname = backend["nickname"] { backend["savedNickname"] = nickname }
            for status in tree.nodes where status.role == "status" { try tree.update(status.ref, ["value": .string("Saved")]); delta[status.ref] = .string("Saved") }
        } else { throw fixtureError("Unsupported fixture edit", .notApplicable) }
        if let value { try tree.update(ref, ["value": value]) }
    }

    mutating func tabs(session: String, closing: Bool) throws -> FixtureFields {
        guard var tabs = backend["tabs"]?.objectValue, var sessions = backend["sessions"]?.objectValue,
              sessions[session] == .string("connected") else { throw fixtureError("No active tab lease", .foreignContextDenied) }
        let owned = tabs.keys.filter { tabs[$0]?["owner"] == .string(session) && tabs[$0]?["open"] == .bool(true) }.sorted()
        if !closing {
            var fields: FixtureFields = ["tabs": .array(owned.map(JSONValue.string))]
            if owned.count == 1, let tab = tabs[owned[0]] { fields["url"] = tab["url"]; fields["revision"] = tab["revision"] }
            return fields
        }
        var closed: [JSONValue] = [], released: [JSONValue] = []
        for key in owned {
            guard var tab = tabs[key]?.objectValue else { throw fixtureError("Invalid fixture tab") }
            switch tab["provenance"] {
            case .string("borrowed"): tab["owner"] = .null; released.append(.string(key))
            case .string("created"), .string("created-popup"): tab["open"] = .bool(false); closed.append(.string(key))
            default: throw fixtureError("Unknown tab provenance")
            }
            tabs[key] = .object(tab)
        }
        sessions[session] = .string("disconnected"); backend["sessions"] = .object(sessions); backend["tabs"] = .object(tabs)
        backend["releasedTabs"] = .array((backend["releasedTabs"]?.arrayValue ?? []) + released); try backend.increment("closeCount", by: closed.count)
        return ["closed": .array(closed), "released": .array(released), "disconnected": .string(session)]
    }
}
