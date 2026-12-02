import Foundation
import MCLContracts

public actor SemanticEngine: SemanticProjectorProtocol {
    private var cache: ViewCache
    private var images = ImageDeduplicator()
    private let now: @Sendable () -> ContinuousClock.Instant

    public init() {
        cache = ViewCache()
        now = { ContinuousClock.now }
    }

    init(cache: ViewCache, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.cache = cache; self.now = now
    }

    public func project(snapshot: SemanticSnapshot, clientID: String, sinceReceipt: String? = nil,
                        budget: ProjectionBudget = ProjectionBudget()) -> ProjectedView {
        let time = now(), key = ViewCache.Key(client: clientID, target: snapshot.targetHandle)
        cache.expire(at: time)
        let projection = Projection(snapshot, budget: budget)
        var outline = projection.outline(), mode = "full", text: String?
        var baseline = Baseline(snapshot, budget: budget, outline: outline)
        if let sinceReceipt {
            let prior = cache.lookup(sinceReceipt, for: key, now: time)
            switch prior.map({ SemanticDiff.compare($0, baseline, fullText: outline.text) }) ?? .reset("unknown_receipt") {
            case .same:
                mode = "same"; text = CompactNotation.atom(snapshot.laneAlias) + " " + CompactNotation.atom(snapshot.revision) + " same"
            case .delta(let patch): mode = "diff"; text = patch
            case .reset(let reason):
                mode = "reset"; outline = projection.outline(reset: reason)
                baseline = Baseline(snapshot, budget: budget, outline: outline)
            }
        }
        let receipt = cache.store(baseline, for: key, now: time)
        return ProjectedView(receipt: receipt, mode: mode, compactText: text ?? outline.text, complete: outline.complete,
                             omittedCount: outline.omitted, cursor: outline.cursor, nodes: outline.nodes)
    }

    public func find(snapshot: SemanticSnapshot, query: FindQuery) -> FindResult {
        SemanticSearch.run(snapshot: snapshot, query: query)
    }

    public func deduplicateImage(clientID: String, targetHandle: String, payload: ImagePayload, force: Bool = false) -> ImagePayload {
        images.check(client: clientID, target: targetHandle, payload: payload, pixels: nil, force: force)
    }

    public func deduplicateImage(clientID: String, targetHandle: String, payload: ImagePayload, canonicalPixels: Data,
                                 force: Bool = false) -> ImagePayload {
        images.check(client: clientID, target: targetHandle, payload: payload, pixels: canonicalPixels, force: force)
    }
}
