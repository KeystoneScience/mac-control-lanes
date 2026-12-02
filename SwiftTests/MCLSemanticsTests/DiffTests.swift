import Foundation
import MCLContracts
@testable import MCLSemantics
import Testing

@Suite struct DiffTests {
    private var padding: [SemanticNode] {
        (1...9).map { SemanticNode(ref: "f\($0)", role: "AXStaticText", label: "Unchanged reference line \($0)") }
    }

    @Test func identicalProjectionIsTinyEvenIfCollapsedContentChanged() async {
        let engine = SemanticEngine(), nodes = notes()
        let first = await engine.project(snapshot: snapshot(nodes), clientID: "A")
        let updated = nodes.map { $0.ref == "r201" ? SemanticNode(ref: $0.ref, parentRef: "e2", role: "AXRow", label: "Changed") : $0 }
        let second = await engine.project(snapshot: snapshot(updated, "r2"), clientID: "A", sinceReceipt: first.receipt)
        #expect(second.mode == "same" && second.compactText == "N1 r2 same")
    }

    @Test func minimalReplayOrdersRemovalAdditionAndFieldChanges() async {
        let engine = SemanticEngine(), root = SemanticNode(ref: "e2", role: "AXGroup", label: "Panel")
        let saved = SemanticNode(ref: "e17", parentRef: "e2", role: "button", label: "Save")
        let prior = padding + [root, saved, SemanticNode(ref: "e42", parentRef: "e2", role: "group", label: "Old"),
                               SemanticNode(ref: "e43", parentRef: "e42", role: "txt", label: "Leaf"),
                               SemanticNode(ref: "e31", parentRef: "e2", role: "textbox", label: "Body", value: "A")]
        let next = padding + [root, saved, SemanticNode(ref: "e51", parentRef: "e2", role: "button", label: "Undo"),
                              SemanticNode(ref: "e52", parentRef: "e51", role: "txt", label: "Tip"),
                              SemanticNode(ref: "e31", parentRef: "e2", role: "textbox", label: "Body", value: "B", focused: true)]
        let first = await engine.project(snapshot: snapshot(prior), clientID: "A")
        let second = await engine.project(snapshot: snapshot(next, "r2"), clientID: "A", sinceReceipt: first.receipt)
        #expect(second.mode == "diff")
        #expect(second.compactText == """
            N1 r1>r2 diff
            -e43
            -e42
            +e51 btn "Undo" parent=e2 after=e17
            +e52 txt "Tip" parent=e51 after=null
            ~e31 focused=true value="B"
            """)
        let clear = next.dropLast() + [SemanticNode(ref: "e31", parentRef: "e2", role: "textbox", label: "Body")]
        let third = await engine.project(snapshot: snapshot(Array(clear), "r3"), clientID: "A", sinceReceipt: second.receipt)
        #expect(third.compactText.contains("~e31 focused=false value=null"))
    }

    @Test func isolatedReceiptHistoryEvenWhenSourceRevisionsCollide() async {
        let engine = SemanticEngine(), data = snapshot(padding)
        let alice = await engine.project(snapshot: data, clientID: "Alice")
        let bob = await engine.project(snapshot: data, clientID: "Bob")
        #expect(alice.receipt != bob.receipt)
        let foreign = await engine.project(snapshot: data, clientID: "Bob", sinceReceipt: alice.receipt)
        let unknown = await engine.project(snapshot: data, clientID: "Alice", sinceReceipt: "made-up")
        let target = await engine.project(snapshot: snapshot(padding, target: "other"), clientID: "Alice", sinceReceipt: alice.receipt)
        let generation = await engine.project(snapshot: snapshot(padding, generation: 2), clientID: "Alice", sinceReceipt: alice.receipt)
        let scope = await engine.project(snapshot: data, clientID: "Alice", sinceReceipt: alice.receipt, budget: .init(includeBounds: true))
        for reset in [foreign, unknown, target, generation, scope] {
            #expect(reset.mode == "reset" && reset.compactText.hasPrefix("N1 r1 reset reason="))
            #expect(reset.nodes.count == padding.count)
        }
        #expect(generation.compactText.contains("reason=generation"))
        #expect(scope.compactText.contains("reason=scope"))
    }

    @Test func ninthRevisionEvictsLeastRecentlyUsed() async {
        let engine = SemanticEngine(), nodes = padding
        var receipts: [String] = []
        for number in 1...8 {
            receipts.append(await engine.project(snapshot: snapshot(nodes, "r\(number)"), clientID: "A").receipt)
        }
        _ = await engine.project(snapshot: snapshot(nodes, "r1"), clientID: "A", sinceReceipt: receipts[0])
        _ = await engine.project(snapshot: snapshot(nodes, "r9"), clientID: "A")
        let kept = await engine.project(snapshot: snapshot(nodes, "r9"), clientID: "A", sinceReceipt: receipts[0])
        let gone = await engine.project(snapshot: snapshot(nodes, "r9"), clientID: "A", sinceReceipt: receipts[1])
        #expect(kept.mode == "same" && gone.mode == "reset")
    }

    @Test func cacheEnforcesByteBudgetAndFiveMinuteIdleTTL() {
        var cache = ViewCache(), time = ContinuousClock.now
        let data = snapshot(padding)
        let key = ViewCache.Key(client: "A", target: "N1"), budget = ProjectionBudget()
        let baseline = Baseline(data, budget: budget, outline: Projection(data, budget: budget).outline())
        let receipt = cache.store(baseline, for: key, now: time)
        time = time.advanced(by: .seconds(299)); cache.expire(at: time)
        #expect(cache.lookup(receipt, for: key, now: time) != nil)
        time = time.advanced(by: .seconds(300)); cache.expire(at: time)
        #expect(cache.lookup(receipt, for: key, now: time) == nil)
        var small = ViewCache(byteLimit: baseline.cost + 3)
        let old = small.store(baseline, for: key, now: time)
        let fresh = SemanticSnapshot(laneAlias: "N1", targetHandle: "notes", revision: "r2", generation: 1, nodes: padding)
        let next = Baseline(fresh, budget: budget, outline: Projection(fresh, budget: budget).outline())
        let new = small.store(next, for: key, now: time)
        #expect(small.lookup(old, for: key, now: time) == nil && small.lookup(new, for: key, now: time) != nil)
    }

    @Test func partialOrTruncatedSnapshotsNeverEmitRemovals() async {
        let engine = SemanticEngine(), first = await engine.project(snapshot: snapshot(padding), clientID: "A")
        for data in [snapshot(Array(padding.dropFirst()), "r2", complete: false),
                     snapshot(Array(padding.dropFirst()), "r2", truncated: "deadline")] {
            let changed = await engine.project(snapshot: data, clientID: "A", sinceReceipt: first.receipt)
            #expect(changed.mode == "reset" && !changed.complete && changed.compactText.contains("next=recapture"))
            #expect(!changed.compactText.contains("\n-") && changed.compactText.contains("reason=partial"))
        }
        let budget = ProjectionBudget(maxRecords: 2)
        let partial = await engine.project(snapshot: snapshot(padding), clientID: "A", budget: budget)
        let changed = await engine.project(snapshot: snapshot(Array(padding.dropFirst()), "r2"), clientID: "A", sinceReceipt: partial.receipt, budget: budget)
        #expect(changed.mode == "reset" && !changed.compactText.contains("\n-"))
    }

    @Test func largePatchFallsBackToBoundedFreshView() async {
        let engine = SemanticEngine(), first = await engine.project(snapshot: snapshot(padding), clientID: "A")
        let replacement = await engine.project(snapshot: snapshot([.init(ref: "new", role: "button", label: "OK")], "r2"),
                                               clientID: "A", sinceReceipt: first.receipt)
        #expect(replacement.compactText == "N1 r2 reset reason=size\nnew btn \"OK\"")
        let short = await engine.project(snapshot: snapshot(padding), clientID: "A", sinceReceipt: "expired", budget: .init(maxEstimatedTokens: 20))
        #expect(short.mode == "reset" && !short.complete && CompactNotation.estimate(short.compactText) <= 20)
    }

    @Test func reordersOnlyMovedSiblingsAndResetsForRemovedAncestor() async {
        let engine = SemanticEngine(), nodes = padding
        let prior = await engine.project(snapshot: snapshot(nodes), clientID: "A")
        let reorder = await engine.project(snapshot: snapshot(Array(nodes.dropFirst()) + [nodes[0]], "r2"), clientID: "A", sinceReceipt: prior.receipt)
        #expect(reorder.compactText == "N1 r1>r2 diff\n~f1 parent=null after=f9")
        let old = nodes + [.init(ref: "group", role: "group"), .init(ref: "kid", parentRef: "group", role: "btn")]
        let before = await engine.project(snapshot: snapshot(old), clientID: "A")
        let after = await engine.project(snapshot: snapshot(nodes + [.init(ref: "kid", role: "btn")], "r3"), clientID: "A", sinceReceipt: before.receipt)
        #expect(after.mode == "reset" && after.compactText.contains("reason=subtree"))
    }

    @Test func anAdditionCanPrecedeAReparentedSiblingWithoutResetting() async {
        let engine = SemanticEngine(), group = SemanticNode(ref: "group", role: "group"), old = padding + [group]
        let before = await engine.project(snapshot: snapshot(old), clientID: "A")
        let updated = Array(padding.dropFirst()) + [group, .init(ref: "f1", parentRef: "group", role: "AXStaticText", label: "Unchanged reference line 1"),
                                                     .init(ref: "new", parentRef: "group", role: "button", label: "Go")]
        let after = await engine.project(snapshot: snapshot(updated, "r2"), clientID: "A", sinceReceipt: before.receipt)
        #expect(after.compactText == "N1 r1>r2 diff\n+new btn \"Go\" parent=group after=null\n~f1 parent=group after=null")
    }
}
