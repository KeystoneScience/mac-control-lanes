import Foundation
import MCLContracts
@testable import MCLSemantics
import Testing

@Suite struct SemanticEdgeTests {
    @Test func malformedComponentsCannotAuthorizeScopesCountsOrRemovals() async {
        let engine = SemanticEngine(), clean = await engine.project(snapshot: snapshot(notes()), clientID: "A")
        let nodes: [SemanticNode] = [
            .init(ref: "self", parentRef: "self", role: "button"),
            .init(ref: "a", parentRef: "b", role: "button"), .init(ref: "b", parentRef: "a", role: "button"),
            .init(ref: "below", parentRef: "b", role: "button"), .init(ref: "", role: "button"),
            .init(ref: "dup", role: "button"), .init(ref: "dup", role: "button"),
            .init(ref: "ambiguous", parentRef: "dup", role: "button"),
            .init(ref: "orphan", parentRef: "missing", role: "button", label: "Detached", childCount: 200),
            .init(ref: "leaf", parentRef: "orphan", role: "button"), .init(ref: "root", role: "button")]
        let data = snapshot(nodes, "r2")
        let view = await engine.project(snapshot: data, clientID: "A", sinceReceipt: clean.receipt)
        #expect(!view.complete && view.mode == "reset" && view.omittedCount == 8)
        #expect(view.nodes.map(\.ref) == ["orphan", "leaf", "root"] && !view.compactText.contains("\n-"))
        let all = await engine.find(snapshot: data, query: .init(role: "button"))
        #expect(all.totalKnown == nil && all.matches.map(\.node.ref) == view.nodes.map(\.ref))
        #expect(all.matches.first?.node.parentRef == nil && all.matches.first?.node.childCount == nil)
        for ref in ["a", "b", "self", "below", "", "dup", "ambiguous", "missing"] {
            let scoped = await engine.find(snapshot: data, query: .init(role: "button", withinRef: ref))
            #expect(scoped.matches.isEmpty && scoped.compactText.contains("reason=scope"))
        }
        let later = await engine.project(snapshot: snapshot([], "r3"), clientID: "A", sinceReceipt: view.receipt)
        #expect(later.mode == "reset" && !later.compactText.contains("\n-"))
    }

    @Test func emptyAndTinySnapshotsRespectEveryBudgetEvenWhenUnchanged() async {
        let engine = SemanticEngine(), empty = snapshot([])
        for cap in [Int.min, 0, 1, 2, 3, 4, Int.max] {
            let budget = ProjectionBudget(maxRecords: 0, maxEstimatedTokens: cap)
            let first = await engine.project(snapshot: empty, clientID: "A", budget: budget)
            let second = await engine.project(snapshot: empty, clientID: "A", sinceReceipt: first.receipt, budget: budget)
            for result in [first, second] {
                #expect(result.nodes.isEmpty && result.omittedCount == 0)
                #expect(CompactNotation.estimate(result.compactText) <= max(cap, 0))
            }
            #expect(first.complete == (cap >= 2))
        }
        let result = await engine.find(snapshot: empty, query: .init(role: "row"))
        #expect(result.totalKnown == 0 && result.coverage == "complete" && result.cursor == nil)
    }

    @Test func contradictorySourceChildCountCannotProveARemoval() async {
        let parent = SemanticNode(ref: "p", role: "list", childCount: 2)
        let nodes = [parent, .init(ref: "a", parentRef: "p", role: "row"), .init(ref: "b", parentRef: "p", role: "row")]
        let engine = SemanticEngine(), baseline = await engine.project(snapshot: snapshot(nodes), clientID: "A")
        let sparse = snapshot(Array(nodes.dropLast()), "r2")
        let changed = await engine.project(snapshot: sparse, clientID: "A", sinceReceipt: baseline.receipt)
        #expect(baseline.complete && !changed.complete && changed.mode == "reset" && !changed.compactText.contains("\n-"))
        let found = await engine.find(snapshot: sparse, query: .init(role: "row"))
        #expect(found.matches.count == 1 && found.totalKnown == nil)
    }

    @Test func truncationPreservesClustersAndNeverOpensUnterminatedBidiScopes() async {
        let family = "👩🏽‍💻", flag = "🇺🇸", accent = "e\u{301}"
        let value = family + flag + accent + "Z"
        for (limit, prefix) in [(-1, ""), (0, ""), (1, family), (2, family + flag), (3, family + flag + accent)] {
            let excerpt = CompactNotation.excerpt(value, limit: limit)
            #expect(excerpt.more && excerpt.text.utf8.elementsEqual((prefix + "…").utf8))
        }
        #expect(!CompactNotation.excerpt(value, limit: Int.max).more)
        let balanced = "a\u{2066}b\u{202e}c\u{202c}d\u{2069}"
        for limit in 2..<balanced.count { #expect(CompactNotation.excerpt(balanced, limit: limit).text == "a…") }
        #expect(CompactNotation.excerpt(balanced + "xyz", limit: balanced.count).text == balanced + "…")
        for malformed in ["\u{202e}dangling", "\u{2066}no end", "\u{2069}extra", "\u{202c}extra"] {
            let excerpt = CompactNotation.excerpt("body" + malformed + String(repeating: "x", count: 120), limit: 120)
            #expect(excerpt.text == "body…" && excerpt.more)
        }
        let data = snapshot([.init(ref: "field", role: "textbox", label: "Body", value: "ok\u{202e}" + String(repeating: "x", count: 200))])
        let engine = SemanticEngine(), view = await engine.project(snapshot: data, clientID: "A")
        let hit = await engine.find(snapshot: data, query: .init(text: "body"))
        #expect(view.nodes.first?.value == "ok…" && hit.matches.first?.node.value == "ok…")
        #expect(view.compactText.contains("more=text") && hit.compactText.contains("more=text"))
        for (prefix, suffix) in [("longprefix", "\u{301}"), ("prefix👩", "‍💻"), ("prefix🇺", "🇸"), ("longprefix\r", "\n")] {
            #expect(CompactNotation.appendedValue(from: CompactNotation.atom(prefix), to: CompactNotation.atom(prefix + suffix)) == nil)
        }
    }

    @Test func normalizationOnlyChangesAndOptionalFieldsReplayExactly() async {
        let engine = SemanticEngine(), padding = [SemanticNode(ref: "pad", role: "txt", label: String(repeating: "z", count: 250))]
        let before = SemanticNode(ref: "f", role: "edit", label: "café", value: "eight café", identifier: "field", checked: false,
                                  bounds: .init(x: -0.0, y: 1, width: 12.5, height: 20), extraState: ["kind": "warn"])
        let after = SemanticNode(ref: "f", role: "edit", label: "cafe\u{301}", value: "eight cafe\u{301}")
        let budget = ProjectionBudget(includeBounds: true)
        let first = await engine.project(snapshot: snapshot(padding + [before]), clientID: "A", budget: budget)
        let second = await engine.project(snapshot: snapshot(padding + [after], "r2"), clientID: "A", sinceReceipt: first.receipt, budget: budget)
        #expect(first.compactText.contains("box=-0,1,12.5,20") && first.nodes.last?.identifier == "field")
        #expect(second.mode == "diff" && second.compactText.utf8.elementsEqual("N1 r1>r2\n~f label=\"cafe\u{301}\" checked=null =\"eight cafe\u{301}\" id=null state=null box=null".utf8))
        let secret = SemanticNode(ref: "pwd", role: "edit", label: "Contains SECRET", value: "SECRET", identifier: "SECRET", secure: true, extraState: ["text": "SECRET"])
        let secure = await engine.project(snapshot: snapshot([secret]), clientID: "A")
        #expect(secure.nodes.first?.identifier == "SECRET" && secure.compactText.contains("SECRET"))
        let invalidBox = SemanticNode(ref: "f", role: "button", bounds: .init(x: .nan, y: 1, width: 2, height: 3))
        let safeBox = await engine.project(snapshot: snapshot([invalidBox]), clientID: "A", budget: budget)
        #expect(safeBox.nodes.first?.bounds == nil && !safeBox.compactText.contains("box="))
    }

    @Test func opaqueIdentifiersCannotCrossByteDistinctUnicodeScopes() async {
        let precomposed = "café", decomposed = "cafe\u{301}", engine = SemanticEngine()
        let root = SemanticNode(ref: precomposed, role: "group"), data = snapshot([root], precomposed)
        let first = await engine.project(snapshot: data, clientID: precomposed)
        let other = await engine.project(snapshot: data, clientID: decomposed, sinceReceipt: first.receipt)
        let revision = await engine.project(snapshot: snapshot([root], decomposed), clientID: precomposed)
        #expect(other.mode == "reset" && other.receipt != first.receipt && revision.receipt != first.receipt)
        let wrongScope = await engine.find(snapshot: data, query: .init(role: "group", withinRef: decomposed))
        #expect(wrongScope.matches.isEmpty && wrongScope.compactText.contains("reason=scope"))
        let wrongParent = snapshot([root, .init(ref: "b", parentRef: decomposed, role: "button")])
        let detached = await engine.project(snapshot: wrongParent, clientID: "A")
        #expect(!detached.complete && detached.nodes.last?.parentRef == nil)
        let image = ImagePayload(imageID: "i", sha256: "", mimeType: "image/png", width: 1, height: 1, dataBase64: "AQ==")
        _ = await engine.deduplicateImage(clientID: "A", targetHandle: precomposed, payload: image)
        let foreignImage = await engine.deduplicateImage(clientID: "A", targetHandle: decomposed, payload: image)
        #expect(!foreignImage.sameImage && foreignImage.dataBase64 != nil)
    }

    @Test func globalByteEvictionIsLRUAcrossScopesAndTTLIsEnforcedOnAccess() {
        let data = snapshot([]), budget = ProjectionBudget(), now = ContinuousClock.now
        let baseline = Baseline(data, budget: budget, outline: Projection(data, budget: budget).outline())
        let keys = ["a", "b", "c"].map { ViewCache.Key(client: $0, target: "x") }, cost = baseline.cost + 2
        var cache = ViewCache(byteLimit: 2 * cost)
        let first = cache.store(baseline, for: keys[0], now: now), second = cache.store(baseline, for: keys[1], now: now)
        #expect(cache.lookup(first, for: keys[1], now: now) == nil)
        #expect(cache.lookup(first, for: keys[0], now: now) != nil)
        let third = cache.store(baseline, for: keys[2], now: now)
        #expect(cache.retainedBytes == 2 * cost && cache.lookup(second, for: keys[1], now: now) == nil)
        #expect(cache.lookup(third, for: keys[2], now: now.advanced(by: .seconds(299))) != nil)
        let later = now.advanced(by: .seconds(300))
        #expect(cache.lookup(first, for: keys[0], now: later) == nil && cache.retainedBytes == cost)
        let oversized = ViewCache.Key(client: String(repeating: "x", count: 2 * cost), target: "x")
        let miss = cache.store(baseline, for: oversized, now: later)
        #expect(cache.lookup(miss, for: oversized, now: later) == nil && cache.retainedBytes == cost)
        cache.expire(at: later.advanced(by: .seconds(299)))
        #expect(cache.retainedBytes == 0)
        var standard = ViewCache()
        #expect(standard.capacity == 8 && standard.byteLimit == 2 * 1024 * 1024 && standard.ttl == .seconds(300))
        let large = String(repeating: "x", count: 1_050_000), key = ViewCache.Key(client: "a", target: large)
        let largeReceipt = standard.store(baseline, for: key, now: now)
        _ = standard.store(baseline, for: .init(client: "b", target: large), now: now)
        #expect(standard.lookup(largeReceipt, for: key, now: now) == nil && standard.retainedBytes <= standard.byteLimit)
    }

    @Test func imageCacheBoundsScopesMetadataAndUsesFiveMinuteIdleExpiry() {
        let now = ContinuousClock.now
        var cache = ImageDeduplicator()
        func image(_ target: Int, at time: ContinuousClock.Instant, id: String = "i") -> ImagePayload {
            cache.check(client: "A", target: String(target), payload: .init(imageID: id, sha256: "", mimeType: "image/png", width: 1,
                        height: 1, dataBase64: "AQ=="), pixels: nil, force: false, now: time)
        }
        for target in 0..<256 { #expect(!image(target, at: now).sameImage) }
        #expect(image(0, at: now).sameImage && !image(256, at: now).sameImage)
        #expect(image(0, at: now).sameImage && !image(1, at: now).sameImage)
        #expect(image(0, at: now.advanced(by: .seconds(299))).sameImage)
        #expect(!image(0, at: now.advanced(by: .seconds(599))).sameImage)
        let long = String(repeating: "x", count: 9000), later = now.advanced(by: .seconds(600))
        #expect(image(0, at: later, id: long).dataBase64 != nil)
        #expect(image(0, at: later, id: long).dataBase64 != nil && !image(0, at: later).sameImage)
        #expect(image(0, at: later, id: "").dataBase64 != nil && !image(0, at: later).sameImage)
    }
}
