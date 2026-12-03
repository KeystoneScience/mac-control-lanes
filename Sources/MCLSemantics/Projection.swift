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
    let byteCount: Int

    var text: String {
        var result = header
        result.reserveCapacity(byteCount)
        for record in records {
            result.append("\n")
            if record.depth > 0 { result.append(String(repeating: " ", count: record.depth)) }
            result.append(record.body)
        }
        return result
    }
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
    private var parents: [Int]
    private var depth: [Int]
    private var jumps: [[Int]] = []
    private var regions: [Int: Repetition] = [:]
    private var priority: [Int] = []
    private var semanticOrder: [Int] = []
    private var candidates: [Int] = []

    init(_ snapshot: SemanticSnapshot, budget: ProjectionBudget) {
        source = snapshot
        graph = SemanticGraph(snapshot)
        self.budget = budget
        let count = snapshot.nodes.count
        parents = Array(repeating: -1, count: count)
        depth = Array(repeating: 0, count: count)
        var nearest = parents, siblings: [Int: [Int]] = [:], roles = Array(repeating: "", count: count)
        for index in graph.order {
            let parent = graph.parents[index].map { nearest[$0] } ?? -1
            let node = graph.nodes[index]
            if SemanticGraph.wrapper(node) { nearest[index] = parent; continue }
            nearest[index] = index
            parents[index] = parent
            depth[index] = parent == -1 ? 0 : depth[parent] + 1
            siblings[parent, default: []].append(index)
            roles[index] = CompactNotation.role(node.role)
            semanticOrder.append(index)
        }
        var neighbors: Set<Int> = []
        let repeatable: Set<String> = ["row", "chk", "radio", "item", "switch", "tab"]
        for (parent, children) in siblings {
            let kinds = Dictionary(grouping: children.filter { repeatable.contains(roles[$0]) }) { roles[$0] }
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
            if critical.contains(index), parents[index] != -1 { critical.insert(parents[index]) }
        }
        var hidden: Set<Int> = [], activeRegion: Set<Int> = []
        var ranks = Array(repeating: 0, count: count), distances = ranks, positions = ranks
        var lastAnchor: Int?
        for (position, index) in semanticOrder.enumerated() {
            let node = graph.nodes[index], parent = parents[index], role = roles[index]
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
            let position = positions[index]
            if ranks[index] <= 3 { nextAnchor = position }
            if let nextAnchor { distances[index] = min(distances[index], nextAnchor - position) }
        }
        priority = candidates.sorted {
            (ranks[$0], ranks[$0] == 6 ? distances[$0] : 0, positions[$0]) <
            (ranks[$1], ranks[$1] == 6 ? distances[$1] : 0, positions[$1])
        }
        let maxDepth = min(depth.max() ?? 0, max(0, budget.maxRecords))
        if maxDepth > 0 {
            jumps.append(parents)
            var distance = 1
            while distance <= maxDepth / 2 {
                let previous = jumps[jumps.count - 1]
                jumps.append(previous.map { $0 == -1 ? -1 : previous[$0] })
                distance *= 2
            }
        }
    }

    func outline(reset: String? = nil) -> Outline {
        if source.desktopPresentation == true { return fit(header: reset.map { " reset=\($0)" } ?? "") }
        let prefix = CompactNotation.atom(source.laneAlias) + " " + CompactNotation.atom(source.revision)
        let mode = reset.map { " reset reason=" + $0 } ?? ""
        if !graph.complete {
            let partial = reset.map { "reset reason=" + $0 + ($0 == "partial" ? "" : " partial") } ?? "partial"
            return fit(header: prefix + " " + partial + " next=recapture")
        }
        if candidates.count <= max(0, budget.maxRecords) {
            let first = fit(header: prefix + mode)
            if first.complete { return first }
        }
        return fit(header: prefix + (reset == nil ? " partial reason=budget" : mode + " partial"))
    }

    private func fit(header: String) -> Outline {
        let recordLimit = max(0, budget.maxRecords), tokenLimit = max(0, budget.maxEstimatedTokens)
        typealias Row = (SemanticNode, OutlineRecord)
        var built: [Int: Row] = [:], pathBytes: [Int: Int] = [-1: 0]
        var shown: [Int: Int] = [:], usedBytes = header.utf8.count
        func rootSummary(_ count: Int) -> String {
            guard let region = regions[-1] else { return "" }
            let fields = region.fields(shown: count, complete: graph.complete)
            return " " + CompactNotation.outlineFields(fields).joined(separator: " ")
        }
        usedBytes += rootSummary(0).utf8.count
        func build(_ index: Int, _ count: Int) -> (SemanticNode, OutlineRecord) {
            let raw = graph.nodes[index], parent = parents[index]
            let excerpt = raw.value.map { CompactNotation.excerpt($0, limit: budget.maxValueExcerptChars) }
            let node = CompactNotation.node(raw, parent: parent == -1 ? nil : graph.nodes[parent].ref,
                                            value: excerpt?.text, bounds: budget.includeBounds, counts: graph.complete)
            var fields = CompactNotation.fields(node, more: !node.secure && excerpt?.more == true, desktop: source.desktopPresentation == true)
            if let region = regions[index] { fields.merge(region.fields(shown: count, complete: graph.complete)) { $1 } }
            return (node, OutlineRecord(ref: node.ref, parent: node.parentRef, depth: depth[index], fields: fields))
        }
        for index in priority {
            if built.count == recordLimit || (usedBytes + 3) / 3 > tokenLimit { break }
            if built[index] != nil || depth[index] >= recordLimit || (usedBytes + depth[index] + 3) / 3 > tokenLimit { continue }
            var first = index
            if parents[index] != -1 && built[parents[index]] == nil {
                for level in jumps.indices.reversed() {
                    let ancestor = jumps[level][first]
                    if ancestor != -1 && built[ancestor] == nil { first = ancestor }
                }
            }
            guard depth[index] - depth[first] < recordLimit - built.count else { continue }
            let anchor = parents[first]
            var next = index, unmeasured: [Int] = [], measured: [Int: Row] = [:]
            while pathBytes[next] == nil { unmeasured.append(next); next = parents[next] }
            var bytes = pathBytes[next]!
            for added in unmeasured.reversed() {
                let row = build(added, 0)
                measured[added] = row
                bytes += 1 + depth[added] + row.1.body.utf8.count
                pathBytes[added] = bytes
            }
            var cost = usedBytes + bytes - pathBytes[anchor]!
            if let previous = shown[anchor], regions[anchor]?.members.contains(first) == true {
                cost += String(previous + 1).utf8.count - String(previous).utf8.count
            }
            guard (cost + 2) / 3 <= tokenLimit else { continue }
            usedBytes = cost
            next = index
            while next != anchor {
                var row = measured[next] ?? build(next, 0)
                if let count = shown[next] { row.1.fields["shown"] = String(count) }
                built[next] = row
                let parent = parents[next]
                if regions[parent]?.members.contains(next) == true { shown[parent, default: 0] += 1 }
                next = parent
            }
            if let count = shown[anchor] { built[anchor]?.1.fields["shown"] = String(count) }
        }
        let pairs = candidates.compactMap { built[$0] }, summary = rootSummary(shown[-1, default: 0])
        let fits = CompactNotation.estimate(header + summary) <= tokenLimit
        let complete = fits && graph.complete && built.count == candidates.count
        let cursor = complete ? nil : priority.first { built[$0] == nil }.map { graph.nodes[$0].ref }
        return Outline(header: fits ? header + summary : "", records: pairs.map(\.1), nodes: pairs.map(\.0),
                       complete: complete, omitted: semanticOrder.count - built.count + graph.nodes.count - graph.order.count,
                       cursor: cursor, rootSummary: summary, byteCount: fits ? usedBytes : 0)
    }
}
