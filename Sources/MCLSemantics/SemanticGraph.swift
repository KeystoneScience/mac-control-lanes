import Foundation
import MCLContracts

struct SemanticScope: Hashable {
    let client: String
    let target: String

    static func == (left: Self, right: Self) -> Bool {
        CompactNotation.equal(left.client, right.client) && CompactNotation.equal(left.target, right.target)
    }

    func hash(into hasher: inout Hasher) {
        func add(_ string: String) {
            var value = string
            value.withUTF8 { bytes in
                hasher.combine(bytes.count)
                hasher.combine(bytes: UnsafeRawBufferPointer(bytes))
            }
        }
        add(client); add(target)
    }
}

struct SemanticGraph {
    let nodes: [SemanticNode]
    let byRef: [String: Int]
    let children: [[Int]]
    let parents: [Int?]
    let order: [Int]
    let complete: Bool

    init(_ snapshot: SemanticSnapshot) {
        var index: [String: Int] = [:], ambiguous: Set<String> = []
        for (offset, node) in snapshot.nodes.enumerated() {
            if index.updateValue(offset, forKey: node.ref) != nil || node.ref.isEmpty { ambiguous.insert(node.ref) }
        }
        for ref in ambiguous { index.removeValue(forKey: ref) }
        var sanitized = snapshot.nodes
        for (offset, node) in snapshot.nodes.enumerated() where node.secure {
            sanitized[offset] = CompactNotation.node(node, parent: node.parentRef, value: nil, bounds: true)
        }
        nodes = sanitized
        var children = Array(repeating: [Int](), count: nodes.count), roots: [Int] = []
        var parents = Array<Int?>(repeating: nil, count: nodes.count)
        var valid = ambiguous.isEmpty
        for (offset, node) in nodes.enumerated() where index[node.ref] != nil {
            if let ref = node.parentRef, let parent = index[ref], CompactNotation.equal(ref, nodes[parent].ref) {
                parents[offset] = parent
                children[parent].append(offset)
            } else if let ref = node.parentRef, ambiguous.contains(ref) {
                valid = false
            } else {
                if node.parentRef != nil { valid = false }
                roots.append(offset)
            }
        }
        var stack = Array(roots.reversed()), order: [Int] = []
        while let next = stack.popLast() {
            order.append(next)
            if let expected = nodes[next].childCount, expected != children[next].count { valid = false }
            stack.append(contentsOf: children[next].reversed())
        }
        self.byRef = order.count == nodes.count ? index : Dictionary(uniqueKeysWithValues: order.lazy.map { (snapshot.nodes[$0].ref, $0) })
        self.children = children
        self.parents = parents
        self.order = order
        self.complete = snapshot.complete && snapshot.truncatedBy == nil && valid && order.count == nodes.count
    }

    static func wrapper(_ node: SemanticNode) -> Bool {
        ["axgroup", "axsplitgroup", "generic", "div", "presentation"].contains(node.role.lowercased()) &&
        node.subrole?.isEmpty != false && node.label?.isEmpty != false && node.value?.isEmpty != false && node.identifier?.isEmpty != false &&
        node.actions.isEmpty && !node.focused && !node.selected && node.enabled && node.visible &&
        !node.secure && node.checked == nil && node.extraState?.isEmpty != false
    }

    static func urgent(_ node: SemanticNode) -> Bool {
        func marker(_ raw: String) -> Bool {
            let lower = raw.lowercased()
            return ["modal", "dialog", "sheet", "error", "alert", "invalid"].contains { lower.contains($0) }
        }
        if marker(node.role) || node.subrole.map(marker) == true { return true }
        return node.extraState?.contains { key, value in
            let value = value.lowercased()
            return marker(key) ? !["false", "none", "0", ""].contains(value) :
                (["role", "kind", "live", "aria-live"].contains(key.lowercased()) && (marker(value) || value == "assertive"))
        } == true
    }
}
