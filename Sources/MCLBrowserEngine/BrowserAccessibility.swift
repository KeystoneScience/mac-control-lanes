import CryptoKit
import Foundation
import MCLContracts

struct AXIdentity: Hashable {
    let frame: String
    let generation: UInt64
    let node: String
}

struct TabViewState {
    let handle: String
    var generation: UInt64
    var identities: [AXIdentity: String] = [:]
    var bindings: [String: BrowserNodeBinding] = [:]
    var cursors: [String: PagePosition] = [:]
    var findCursors: [String: SearchPosition] = [:]
    var image: RasterReceipt?

    init(generation: UInt64, handle: String = "t-" + UUID().uuidString) {
        self.handle = handle
        self.generation = generation
    }
}

struct RasterReceipt: Equatable {
    let hash: String, mimeType: String, width: Int, height: Int, crop: RectValue?, imageID: String
}

struct PagePosition: Equatable {
    let revision: String
    let root: String?
    let depth: Int?
    let offset: Int
}

struct SearchPosition: Equatable {
    let revision: String
    let root: String?
    let depth: Int?
    let text: String?
    let role: String?
    let limit: Int
    let cursor: String
}

func digest(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }

private func axValue(_ node: Arguments, _ key: String) -> JSONValue? { node[key]?["value"] }

private func scalarText(_ value: JSONValue?) -> String? {
    switch value {
    case let .string(text): return String(text.prefix(120))
    case let .int(number): return String(number)
    case let .double(number) where number.isFinite: return String(number)
    case let .bool(flag): return String(flag)
    default: return nil
    }
}

struct BrowserAccessibility {
    static func page(_ nodes: [SemanticNode]) -> [SemanticNode] {
        let included = Set(nodes.map(\.ref))
        return nodes.map { node in
            guard let parent = node.parentRef, !included.contains(parent) else { return node }
            return SemanticNode(ref: node.ref, role: node.role, subrole: node.subrole, label: node.label, value: node.value, identifier: node.identifier,
                                focused: node.focused, selected: node.selected, enabled: node.enabled, checked: node.checked, secure: node.secure,
                                visible: node.visible, actions: node.actions, bounds: node.bounds, childCount: node.childCount, extraState: node.extraState)
        }
    }

    static func convert(tree: BrowserAXTree, tab: BrowserBackendTab, lane: String, state: inout TabViewState) throws -> SemanticSnapshot {
        guard tree.documentGeneration == tab.documentGeneration else { throw failure(.staleRef) }
        var nodes: [SemanticNode] = [], current: [AXIdentity: String] = [:], bindings: [String: BrowserNodeBinding] = [:]
        var complete = tree.complete
        var seenFrames = Set<String>()
        var rowCount = 0
        for frame in tree.frames {
            guard ordinaryURL(frame.url) != nil else { complete = false; continue }
            guard seenFrames.insert(frame.id).inserted, frame.nodes.count <= 100_000 - rowCount else { throw failure(.securityUnverified) }
            rowCount += frame.nodes.count
            var rows: [String: Arguments] = [:], parents: [String: String] = [:], children: [String: [String]] = [:]
            var ids: [String] = [], listed = Set<String>(), domIDs = Set<Int>(), sharedDOM = Set<Int>()
            func assign(_ child: String, to parent: String) throws {
                guard parents[child] == nil || parents[child] == parent else { throw failure(.securityUnverified) }
                parents[child] = parent
            }
            for row in frame.nodes {
                guard let ax = row["nodeId"]?.stringValue, !ax.isEmpty, rows[ax] == nil,
                      row["ignored"] == nil || row["ignored"]?.boolValue != nil,
                      row["parentId"] == nil || row["parentId"]?.stringValue != nil,
                      row["childIds"] == nil || row["childIds"]?.arrayValue != nil,
                      row["frameId"] == nil || row["frameId"]?.stringValue == frame.id else { throw failure(.securityUnverified) }
                rows[ax] = row; ids.append(ax)
                if row["ignored"] != .bool(true), let dom = integer(row["backendDOMNodeId"]), !domIDs.insert(dom).inserted { sharedDOM.insert(dom) }
                if let parent = row["parentId"]?.stringValue { try assign(ax, to: parent) }
                for child in row["childIds"]?.arrayValue ?? [] {
                    guard let id = child.stringValue, listed.insert(id).inserted else { throw failure(.securityUnverified) }
                    try assign(id, to: ax); children[ax, default: []].append(id)
                }
            }
            var stack: [(String, String?)] = []
            for ax in ids {
                if let parent = parents[ax], rows[parent] != nil {
                    if !listed.contains(ax) { children[parent, default: []].append(ax) }
                } else {
                    if parents[ax] != nil { complete = false }
                    stack.append((ax, nil))
                }
            }
            stack.reverse()
            var visited = Set<String>()
            while let (ax, parent) = stack.popLast() {
                guard let row = rows[ax] else { complete = false; continue }
                guard visited.insert(ax).inserted else { throw failure(.securityUnverified) }
                if row["ignored"]?.boolValue == true {
                    stack.append(contentsOf: (children[ax] ?? []).reversed().map { ($0, parent) })
                    continue
                }
                let dom = integer(row["backendDOMNodeId"]).flatMap { $0 > 0 && !sharedDOM.contains($0) ? $0 : nil }
                let key = AXIdentity(frame: frame.id, generation: frame.documentGeneration, node: dom.map { "dom:\($0)" } ?? "ax:\(ax)")
                guard current[key] == nil else { throw failure(.ambiguousTarget) }
                let ref = state.identities[key] ?? "r-" + UUID().uuidString
                current[key] = ref
                if let dom {
                    bindings[ref] = BrowserNodeBinding(tabID: tab.id, documentGeneration: tab.documentGeneration, frameID: frame.id, frameGeneration: frame.documentGeneration, backendDOMNodeID: dom)
                }
                stack.append(contentsOf: (children[ax] ?? []).reversed().map { ($0, ref) })
                var properties: Arguments = [:]
                for item in row["properties"]?.arrayValue ?? [] {
                    if let key = item["name"]?.stringValue { properties[key] = item["value"]?["value"] }
                }
                let role = axValue(row, "role")?.stringValue ?? "unknown"
                let secure = row["secure"]?.boolValue == true || properties["protected"]?.boolValue == true || role.lowercased().contains("password")
                let checked = properties["checked"]
                var extra: [String: String] = [:]
                for key in ["required", "readonly", "editable"] { extra[key] = scalarText(properties[key]) }
                if checked == .string("mixed") { extra["checked"] = "mixed" }
                nodes.append(SemanticNode(ref: ref, parentRef: parent, role: String(role.prefix(128)),
                    label: axValue(row, "name")?.stringValue.map { String($0.prefix(512)) },
                    value: secure ? nil : scalarText(axValue(row, "value")),
                    focused: properties["focused"]?.boolValue ?? false, selected: properties["selected"]?.boolValue ?? false,
                    enabled: properties["disabled"]?.boolValue != true,
                    checked: checked?.boolValue ?? checked?.stringValue.flatMap { Bool($0) }, secure: secure, extraState: extra.isEmpty ? nil : extra))
            }
            guard visited.count == rows.count else { throw failure(.securityUnverified) }
        }
        state.identities = current
        state.bindings = bindings
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let revision = "\(tree.documentGeneration)-\(complete)-" + digest(try encoder.encode(nodes)).prefix(20)
        return SemanticSnapshot(laneAlias: lane, targetHandle: state.handle, revision: revision, generation: tree.documentGeneration,
                                complete: complete, truncatedBy: complete ? nil : "frame_coverage", nodes: nodes)
    }

    static func scoped(_ snapshot: SemanticSnapshot, root: String?, depth: Int?) throws -> [SemanticNode] {
        let all = Set(snapshot.nodes.map(\.ref))
        if let root, !all.contains(root) { throw failure(.staleRef) }
        let children = Dictionary(grouping: snapshot.nodes, by: \.parentRef)
        let roots = root.map { ref in snapshot.nodes.filter { $0.ref == ref } } ?? snapshot.nodes.filter { $0.parentRef == nil || !all.contains($0.parentRef!) }
        var stack = Array(roots.reversed().map { ($0, 0) }), seen = Set<String>(), result: [SemanticNode] = []
        while let (node, level) = stack.popLast() {
            guard seen.insert(node.ref).inserted else { throw failure(.securityUnverified) }
            result.append(node)
            if depth == nil || level < depth! { stack.append(contentsOf: (children[node.ref] ?? []).reversed().map { ($0, level + 1) }) }
        }
        if root == nil, depth == nil, seen.count != all.count { throw failure(.securityUnverified) }
        return result
    }
}
