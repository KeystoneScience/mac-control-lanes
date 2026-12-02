import Foundation
import MCLContracts

struct Outline {
    let header: String
    let records: [OutlineRecord]
    let nodes: [SemanticNode]
    let complete: Bool
    let omitted: Int
    let cursor: String?
    let rootSummary: String

    var text: String { ([header] + records.map(\.line)).joined(separator: "\n") }
}

private struct Repetition {
    var members: Set<Int> = []
    var rowsOnly = true

    func fields(shown: Int, complete: Bool) -> [String: String] {
        var fields = ["shown": String(shown)]
        if complete { fields[rowsOnly ? "rows" : "items"] = String(members.count) }
        else { fields["seen"] = String(members.count); fields["total"] = "?" }
        return fields
    }
}

struct Projection {
    let budget: ProjectionBudget
    let graph: SemanticGraph
    private let source: SemanticSnapshot
    private var parents: [Int: Int] = [:]
    private var depth: [Int: Int] = [:]
    private var regions: [Int: Repetition] = [:]
    private var priority: [Int] = []
    private var semanticOrder: [Int] = []
    private var candidates: [Int] = []

    init(_ snapshot: SemanticSnapshot, budget: ProjectionBudget) {
        source = snapshot
        graph = SemanticGraph(snapshot)
        self.budget = budget
        var nearest: [Int: Int] = [:], siblings: [Int: [Int]] = [:], roles: [Int: String] = [:]
        for index in graph.order {
            let parent = graph.parents[index].flatMap { nearest[$0] } ?? -1
            let node = graph.nodes[index]
            if SemanticGraph.wrapper(node) { nearest[index] = parent; continue }
            nearest[index] = index
            parents[index] = parent
            depth[index] = parent == -1 ? 0 : (depth[parent] ?? 0) + 1
            siblings[parent, default: []].append(index)
            roles[index] = CompactNotation.role(node.role)
            semanticOrder.append(index)
        }
        var neighbors: Set<Int> = []
        let repeatable: Set<String> = ["row", "chk", "radio", "item", "switch", "tab"]
        for (parent, children) in siblings {
            let kinds = Dictionary(grouping: children.filter { repeatable.contains(roles[$0]!) }) { roles[$0]! }
            for (kind, members) in kinds {
                let collapsed = members.count > max(1, budget.listCollapseThreshold)
                if collapsed {
                    regions[parent, default: Repetition()].members.formUnion(members)
                    if kind != "row" { regions[parent]?.rowsOnly = false }
                }
                for (offset, index) in members.enumerated() where graph.nodes[index].selected {
                    for adjacent in [offset - 1, offset + 1] where members.indices.contains(adjacent) {
                        let neighbor = members[adjacent], node = graph.nodes[neighbor]
                        if !collapsed || node.checked == true || node.extraState?.isEmpty == false {
                            neighbors.insert(neighbor)
                        }
                    }
                }
            }
        }
        var critical: Set<Int> = [], urgent: Set<Int> = []
        for index in semanticOrder.reversed() {
            let node = graph.nodes[index]
            if SemanticGraph.urgent(node) { urgent.insert(index) }
            if urgent.contains(index) || node.focused || node.selected || roles[index] == "edit" || neighbors.contains(index) {
                critical.insert(index)
            }
            if critical.contains(index), let parent = parents[index], parent != -1 { critical.insert(parent) }
        }
        var hidden: Set<Int> = [], activeRegion: Set<Int> = []
        var ranks: [Int: Int] = [:], distances: [Int: Int] = [:], positions: [Int: Int] = [:]
        var lastAnchor: Int?
        for (position, index) in semanticOrder.enumerated() {
            let node = graph.nodes[index], parent = parents[index]!, role = roles[index]!
            if hidden.contains(parent) || (regions[parent]?.members.contains(index) == true && !critical.contains(index)) {
                hidden.insert(index); continue
            }
            if urgent.contains(index) || activeRegion.contains(parent) { activeRegion.insert(index) }
            let rank: Int
            if urgent.contains(index) { rank = 0 }
            else if node.focused { rank = 1 }
            else if role == "edit" { rank = 2 }
            else if node.selected { rank = 3 }
            else if activeRegion.contains(index) { rank = 4 }
            else if neighbors.contains(index) { rank = 5 }
            else if !node.actions.isEmpty || ["btn", "chk", "radio", "switch", "item", "combo", "link", "slider", "tab"].contains(role) { rank = 6 }
            else if regions[index] != nil { rank = 8 }
            else { rank = 7 }
            if rank <= 3 { lastAnchor = position }
            distances[index] = lastAnchor.map { position - $0 } ?? Int.max
            positions[index] = position
            ranks[index] = rank
            candidates.append(index)
        }
        var nextAnchor: Int?
        for index in candidates.reversed() {
            let position = positions[index]!
            if ranks[index]! <= 3 { nextAnchor = position }
            if let nextAnchor { distances[index] = min(distances[index]!, nextAnchor - position) }
        }
        priority = candidates.sorted {
            (ranks[$0]!, ranks[$0] == 6 ? distances[$0]! : 0, positions[$0]!) <
            (ranks[$1]!, ranks[$1] == 6 ? distances[$1]! : 0, positions[$1]!)
        }
    }

    func outline(reset: String? = nil) -> Outline {
        let prefix = CompactNotation.atom(source.laneAlias) + " " + CompactNotation.atom(source.revision) + " "
        let mode = reset.map { "reset reason=" + $0 } ?? "full"
        if !graph.complete {
            let partial = reset.map { "reset reason=" + $0 + ($0 == "partial" ? "" : " partial") } ?? "partial"
            return fit(header: prefix + partial + " next=recapture")
        }
        let first = fit(header: prefix + mode)
        guard !first.complete else { return first }
        return fit(header: prefix + (reset == nil ? "partial reason=budget" : mode + " partial"))
    }

    private func fit(header: String) -> Outline {
        let recordLimit = max(0, budget.maxRecords), tokenLimit = max(0, budget.maxEstimatedTokens)
        var selected: Set<Int> = [], built: [Int: (SemanticNode, OutlineRecord)] = [:]
        var shown: [Int: Int] = [:], usedBytes = header.utf8.count
        func rootSummary(_ count: Int) -> String {
            guard let region = regions[-1] else { return "" }
            let fields = region.fields(shown: count, complete: graph.complete)
            return CompactNotation.fieldOrder.compactMap { key in fields[key].map { " " + key + "=" + $0 } }.joined()
        }
        usedBytes += rootSummary(0).utf8.count
        func build(_ index: Int, _ count: Int) -> (SemanticNode, OutlineRecord) {
            let raw = graph.nodes[index], parent = parents[index]!
            let excerpt = raw.value.map { CompactNotation.excerpt($0, limit: budget.maxValueExcerptChars) }
            let node = CompactNotation.node(raw, parent: parent == -1 ? nil : graph.nodes[parent].ref,
                                            value: excerpt?.text, bounds: budget.includeBounds, counts: graph.complete)
            var fields = CompactNotation.fields(node, more: !node.secure && excerpt?.more == true)
            if let region = regions[index] { fields.merge(region.fields(shown: count, complete: graph.complete)) { $1 } }
            return (node, OutlineRecord(ref: node.ref, parent: node.parentRef, depth: depth[index]!, fields: fields))
        }
        for index in priority {
            if selected.count == recordLimit { break }
            if selected.contains(index) { continue }
            var missing: [Int] = [], next = index
            while next != -1 && !selected.contains(next) && missing.count < recordLimit - selected.count {
                missing.append(next)
                next = parents[next]!
            }
            guard next == -1 || selected.contains(next) else { continue }
            var delta: [Int: Int] = [:]
            for added in missing {
                let parent = parents[added]!
                if regions[parent]?.members.contains(added) == true { delta[parent, default: 0] += 1 }
            }
            var cost = usedBytes, additions: [Int: (SemanticNode, OutlineRecord)] = [:]
            for added in missing {
                let row = build(added, shown[added, default: 0] + delta[added, default: 0])
                additions[added] = row
                cost += 1 + row.1.depth + row.1.body.utf8.count
            }
            for (parent, extra) in delta where parent == -1 || selected.contains(parent) {
                cost += String(shown[parent, default: 0] + extra).count - String(shown[parent, default: 0]).count
            }
            guard (cost + 2) / 3 <= tokenLimit else { continue }
            usedBytes = cost
            selected.formUnion(missing)
            built.merge(additions) { $1 }
            for (parent, extra) in delta {
                shown[parent, default: 0] += extra
                built[parent]?.1.fields["shown"] = String(shown[parent]!)
            }
        }
        let pairs = candidates.compactMap { built[$0] }, summary = rootSummary(shown[-1, default: 0])
        let fits = CompactNotation.estimate(header + summary) <= tokenLimit
        let complete = fits && graph.complete && selected.count == candidates.count
        let cursor = complete ? nil : priority.first { !selected.contains($0) }.map { graph.nodes[$0].ref }
        return Outline(header: fits ? header + summary : "", records: pairs.map(\.1), nodes: pairs.map(\.0),
                       complete: complete, omitted: semanticOrder.count - selected.count, cursor: cursor, rootSummary: summary)
    }
}
