import Foundation
import MCLContracts
@testable import MCLSemantics
import Testing

@Suite struct SemanticStressTests {
    @Test func tenThousandNodeProjectionAndScopedFind() async {
        let engine = SemanticEngine(), clock = ContinuousClock()
        var nodes: [SemanticNode] = [.init(ref: "root", role: "main", label: "Workspace")]
        for section in 0..<99 {
            let parent = "g\(section)"
            nodes.append(.init(ref: parent, parentRef: "root", role: "list", label: "Section \(section)"))
            for item in 0..<100 {
                nodes.append(.init(ref: "\(parent)-\(item)", parentRef: parent, role: "row", label: item == 72 ? "Needle" : "Record \(item)",
                                   selected: section == 98 && item == 72))
            }
        }
        #expect(nodes.count == 10_000)
        let data = snapshot(nodes), query = FindQuery(text: "needle", role: "row", withinRef: "root", limit: 20)
        var projections: [Duration] = [], searches: [Duration] = []
        for _ in 0..<5 {
            let begin = clock.now
            let view = await engine.project(snapshot: data, clientID: "A")
            let split = clock.now
            let hit = await engine.find(snapshot: data, query: query)
            projections.append(begin.duration(to: split)); searches.append(split.duration(to: clock.now))
            #expect(!view.complete && view.nodes.contains { $0.ref == "g98-72" })
            #expect(hit.totalKnown == 99 && hit.matches.count == 20 && hit.matches.first?.node.ref == "g0-72")
            #expect(hit.matches.last?.ancestorContext == "g19 list \"Section 19\"" && hit.cursor != nil)
        }
        print("10,000 nodes (median of five): projection \(projections.sorted()[2]), find \(searches.sorted()[2])")
    }

    @Test func tenThousandDeepNodesAndCyclesUseNoCallStack() async {
        let count = 10_000, engine = SemanticEngine()
        var chain: [SemanticNode] = (0..<count).map { index in
            .init(ref: "n\(index)", parentRef: index == 0 ? nil : "n\(index - 1)", role: index >= count - 20 ? "button" : "group",
                  label: index == 0 ? "Document" : nil, focused: index == count - 1)
        }
        let budget = ProjectionBudget(maxRecords: count, maxEstimatedTokens: 400)
        let view = await engine.project(snapshot: snapshot(chain), clientID: "A", budget: budget)
        #expect(!view.complete && view.nodes.first?.ref == "n0" && view.nodes.count > 1 && CompactNotation.estimate(view.compactText) <= 400)
        let hits = await engine.find(snapshot: snapshot(chain), query: .init(role: "btn", withinRef: "n0", limit: 20))
        #expect(hits.totalKnown == 20 && hits.matches.allSatisfy { $0.ancestorContext == "n0 group Document" })
        chain[0] = .init(ref: "n0", parentRef: "n9999", role: "group")
        let cyclic = snapshot(chain, "r2")
        let reset = await engine.project(snapshot: cyclic, clientID: "A", sinceReceipt: view.receipt, budget: budget)
        #expect(!reset.complete && reset.omittedCount == count && reset.nodes.isEmpty && !reset.compactText.contains("\n-"))
        let invalid = await engine.find(snapshot: cyclic, query: .init(role: "btn", withinRef: "n0"))
        #expect(invalid.matches.isEmpty && invalid.compactText.contains("reason=scope"))
    }

    @Test func reversedTenThousandSiblingsHaveAMinimalReplayablePatch() {
        let count = 10_000, budget = ProjectionBudget(maxRecords: count, maxEstimatedTokens: Int.max)
        let nodes = (0..<count).map { SemanticNode(ref: "n\($0)", role: "button", label: "Unchanged button with stable descriptive text") }
        let before = snapshot(nodes), after = snapshot(Array(nodes.reversed()), "r2")
        let original = Projection(before, budget: budget).outline(), updated = Projection(after, budget: budget).outline()
        #expect(original.complete && updated.complete && updated.byteCount == updated.text.utf8.count)
        let old = Baseline(before, budget: budget, outline: original), new = Baseline(after, budget: budget, outline: updated)
        let start = ContinuousClock.now
        guard case let .delta(text) = SemanticDiff.compare(old, new, fullBytes: updated.byteCount) else {
            Issue.record("Expected compact reorder"); return
        }
        print("10,000 reversed siblings: diff \(start.duration(to: .now))")
        let lines = text.split(separator: "\n")
        #expect(lines.count == count && lines[1] == "~n9999 after=null" && lines.last == "~n1 after=n2")
        #expect(zip(lines.dropFirst(2), (1..<(count - 1)).reversed()).allSatisfy { $0 == "~n\($1) after=n\($1 + 1)" })
    }

    @Test func nestedRepetitionSummaryChargesExactBytesAcrossDigitBoundaries() {
        var nodes: [SemanticNode] = [.init(ref: "outer", role: "list")]
        for index in 0..<111 {
            let ref = "r\(index)"
            nodes.append(.init(ref: ref, parentRef: "outer", role: "row", selected: true))
            nodes.append(.init(ref: "a\(index)", parentRef: ref, role: "row", selected: true))
            nodes.append(.init(ref: "b\(index)", parentRef: ref, role: "row", selected: true))
        }
        for cap in [0, 14, 55, 120, 410, 1000, 2400, 3200, Int.max] {
            let budget = ProjectionBudget(maxRecords: Int.max, maxEstimatedTokens: cap, listCollapseThreshold: 1)
            let outline = Projection(snapshot(nodes), budget: budget).outline()
            #expect(outline.text.utf8.count == outline.byteCount && CompactNotation.estimate(outline.text) <= cap)
            let visible = Dictionary(grouping: outline.nodes, by: \.parentRef)
            #expect(outline.records.allSatisfy { row in
                row.fields["shown"].map { $0 == String(visible[row.ref]?.count ?? 0) } ?? true
            })
        }
    }
}
