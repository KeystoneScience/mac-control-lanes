import CryptoKit
import Foundation
import MCLContracts

enum SemanticSearch {
    static func run(snapshot: SemanticSnapshot, query: FindQuery) -> FindResult {
        let graph = SemanticGraph(snapshot), text = query.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let role = query.role.flatMap { $0.isEmpty ? nil : CompactNotation.role($0) }
        let header = CompactNotation.atom(snapshot.laneAlias) + " " + CompactNotation.atom(snapshot.revision) + " find"
        func invalid(_ reason: String) -> FindResult {
            FindResult(receipt: snapshot.revision, matches: [], coverage: "partial", compactText: header + " partial total=? reason=" + reason)
        }
        guard !text.isEmpty || role != nil else { return invalid("query") }
        let order: [Int]
        if let root = query.withinRef {
            guard let index = graph.byRef[root] else { return invalid("scope") }
            var scoped: [Int] = [], stack = [index]
            while let next = stack.popLast() {
                scoped.append(next)
                stack.append(contentsOf: graph.children[next].reversed())
            }
            order = scoped
        } else { order = graph.order }

        func cursor(_ offset: Int) -> String {
            let components = [snapshot.targetHandle, snapshot.laneAlias, String(snapshot.generation), snapshot.revision,
                              query.withinRef ?? "", text, role ?? "", String(offset)]
            var digest = SHA256()
            for component in components {
                digest.update(data: Data("\(component.utf8.count):".utf8)); digest.update(data: Data(component.utf8))
            }
            return String(offset) + "." + digest.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
        }
        var start = 0
        if let supplied = query.cursor {
            guard let offset = Int(supplied.prefix(while: { $0 != "." })), offset >= 0, cursor(offset) == supplied
            else { return invalid("cursor") }
            start = offset
        }

        var buckets = Array(repeating: [Int](), count: 5)
        for index in order {
            let node = graph.nodes[index]
            if let role, CompactNotation.role(node.role) != role { continue }
            let label = node.label ?? "", score: Int
            if text.isEmpty { score = 0 }
            else if label.compare(text, options: .caseInsensitive) == .orderedSame { score = 4 }
            else if label.range(of: text, options: [.anchored, .caseInsensitive]) != nil { score = 3 }
            else if label.range(of: text, options: .caseInsensitive) != nil { score = 2 }
            else if !node.secure, [node.value, node.extraState?["text"], node.extraState?["description"]].contains(where: {
                $0?.range(of: text, options: .caseInsensitive) != nil
            }) { score = 1 }
            else { continue }
            buckets[score].append(index)
        }
        let total = buckets.reduce(0) { $0 + $1.count }
        guard start <= total else { return invalid("cursor") }
        let limit = max(1, min(query.limit, 20))
        var skip = start, matches: [FindMatch] = [], bodies: [String] = []
        for score in buckets.indices.reversed() where matches.count < limit {
            if skip >= buckets[score].count { skip -= buckets[score].count; continue }
            for index in buckets[score].dropFirst(skip).prefix(limit - matches.count) {
                let source = graph.nodes[index]
                var parent = source.ref == query.withinRef ? nil : graph.parents[index], fallback: String?, context: String?
                while let ancestor = parent {
                    let node = graph.nodes[ancestor]
                    if !SemanticGraph.wrapper(node) {
                        let description = CompactNotation.atom(node.ref) + " " + CompactNotation.atom(CompactNotation.role(node.role))
                        if fallback == nil { fallback = description }
                        if let label = node.label, !label.isEmpty {
                            context = description + " " + CompactNotation.label(CompactNotation.excerpt(label, limit: 120).text); break
                        }
                    }
                    parent = node.ref == query.withinRef ? nil : graph.parents[ancestor]
                }
                context = context ?? fallback
                let excerpt = source.value.map { CompactNotation.excerpt($0, limit: 120) }
                let node = CompactNotation.node(source, parent: source.parentRef, value: excerpt?.text, bounds: false, counts: graph.complete)
                matches.append(FindMatch(node: node, ancestorContext: context, score: score))
                let row = OutlineRecord(ref: node.ref, parent: node.parentRef, depth: 0,
                                        fields: CompactNotation.fields(node, more: !node.secure && excerpt?.more == true))
                bodies.append(row.body)
            }
            skip = 0
        }
        let end = start + matches.count, next = end < total ? cursor(end) : nil
        let coverage = graph.complete ? "complete" : "partial"
        let info = header + (graph.complete ? " total=" + String(total) : " partial total=?") + (next.map { " cursor=" + $0 } ?? "")
        var lines = [info], index = 0
        while index < matches.count {
            let context = matches[index].ancestorContext
            var end = index + 1
            while end < matches.count && matches[end].ancestorContext == context { end += 1 }
            if let context, end - index > 1 {
                lines.append("in=" + context)
                lines.append(contentsOf: bodies[index..<end].map { " " + $0 })
            } else {
                lines.append(contentsOf: bodies[index..<end].map { $0 + (context.map { " in=" + $0 } ?? "") })
            }
            index = end
        }
        return FindResult(receipt: snapshot.revision, matches: matches, coverage: coverage, totalKnown: graph.complete ? total : nil,
                          cursor: next, compactText: lines.joined(separator: "\n"))
    }
}
