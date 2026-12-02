import Foundation
import MCLContracts

struct Baseline: Equatable {
    let revision: String
    let generation: UInt64
    let lane: String
    let budget: ProjectionBudget
    let records: [OutlineRecord]
    let complete: Bool
    let rootSummary: String

    init(_ snapshot: SemanticSnapshot, budget: ProjectionBudget, outline: Outline) {
        revision = snapshot.revision
        generation = snapshot.generation
        lane = snapshot.laneAlias
        self.budget = budget
        records = outline.records
        complete = outline.complete
        rootSummary = outline.rootSummary
    }

    var cost: Int {
        records.reduce(256 + revision.utf8.count + lane.utf8.count + rootSummary.utf8.count) { bytes, row in
            bytes + 128 + row.ref.utf8.count + (row.parent?.utf8.count ?? 0) + row.fields.reduce(0) {
                $0 + 80 + $1.key.utf8.count + $1.value.utf8.count
            }
        }
    }
}

struct ViewCache {
    struct Key: Hashable { let client: String; let target: String }
    private struct Entry {
        let receipt: String
        let view: Baseline
        let cost: Int
        var touched: ContinuousClock.Instant
    }

    private var lanes: [Key: [Entry]] = [:]
    let capacity: Int
    let byteLimit: Int
    let ttl: Duration

    init(capacity: Int = 8, byteLimit: Int = 2 * 1024 * 1024, ttl: Duration = .seconds(300)) {
        self.capacity = capacity; self.byteLimit = byteLimit; self.ttl = ttl
    }

    mutating func expire(at now: ContinuousClock.Instant) {
        for key in Array(lanes.keys) {
            lanes[key]?.removeAll { $0.touched.duration(to: now) >= ttl }
            if lanes[key]?.isEmpty == true { lanes.removeValue(forKey: key) }
        }
    }

    mutating func lookup(_ receipt: String, for key: Key, now: ContinuousClock.Instant) -> Baseline? {
        guard let index = lanes[key]?.firstIndex(where: { $0.receipt == receipt }),
              var entry = lanes[key]?.remove(at: index) else { return nil }
        entry.touched = now
        lanes[key]?.append(entry)
        return entry.view
    }

    mutating func store(_ view: Baseline, for key: Key, now: ContinuousClock.Instant) -> String {
        if let existing = lanes[key]?.first(where: { $0.view == view })?.receipt {
            _ = lookup(existing, for: key, now: now)
            return existing
        }
        let receipt = UUID().uuidString, cost = view.cost + key.client.utf8.count + key.target.utf8.count
        guard capacity > 0, cost <= byteLimit else { return receipt }
        var lane = lanes.removeValue(forKey: key) ?? []
        var size = lane.reduce(cost) { $0 + $1.cost }
        while lane.count >= capacity || size > byteLimit { size -= lane.removeFirst().cost }
        lane.append(Entry(receipt: receipt, view: view, cost: cost, touched: now))
        lanes[key] = lane
        return receipt
    }
}

enum SemanticDiff {
    enum Result { case same, delta(String), reset(String) }

    static func compare(_ old: Baseline, _ new: Baseline, fullText: String) -> Result {
        guard old.generation == new.generation else { return .reset("generation") }
        guard old.lane == new.lane, old.budget == new.budget else { return .reset("scope") }
        guard old.complete && new.complete else { return .reset("partial") }
        guard old.rootSummary == new.rootSummary else { return .reset("region") }
        if old.records == new.records { return .same }

        let previous = Dictionary(uniqueKeysWithValues: old.records.map { ($0.ref, $0) })
        let current = Dictionary(uniqueKeysWithValues: new.records.map { ($0.ref, $0) })
        let removed = old.records.filter { current[$0.ref] == nil }
        if old.records.contains(where: { row in
            current[row.ref] != nil && row.parent.map { current[$0] == nil } == true
        }) { return .reset("subtree") }

        var lines = removed.sorted { $0.depth > $1.depth }.map { "-" + CompactNotation.atom($0.ref) }
        let siblings = Dictionary(grouping: new.records, by: \.parent)
        var after: [String: String] = [:]
        for group in siblings.values {
            for (prior, next) in zip(group, group.dropFirst()) { after[next.ref] = prior.ref }
        }
        func position(_ row: OutlineRecord, after predecessor: String?, prior: OutlineRecord? = nil) -> String? {
            let parent = "parent=" + (row.parent.map(CompactNotation.atom) ?? "null")
            if let predecessor {
                let after = "after=" + CompactNotation.atom(predecessor)
                return prior.map { $0.parent != row.parent } == true ? parent + " " + after : after
            }
            if let prior, prior.parent == row.parent { return "after=null" }
            return prior == nil && row.parent == nil ? nil : parent
        }

        var moves = Set<String>()
        let originalGroups = Dictionary(grouping: old.records, by: \.parent)
        for (parent, children) in siblings {
            let before = (originalGroups[parent] ?? []).map(\.ref).filter { ref in
                current[ref].map { $0.parent == parent } == true
            }
            let after = children.map(\.ref).filter { ref in previous[ref].map { $0.parent == parent } == true }
            for change in after.difference(from: before) {
                if case let .insert(_, ref, _) = change { moves.insert(ref) }
            }
        }
        for row in new.records {
            if let prior = previous[row.ref], prior.parent != row.parent { moves.insert(row.ref) }
        }
        var stablePredecessor: [String?: String] = [:]
        for row in new.records where !moves.contains(row.ref) {
            if previous[row.ref] == nil {
                let placement = position(row, after: stablePredecessor[row.parent])
                lines.append("+" + row.body + (placement.map { " " + $0 } ?? ""))
            }
            stablePredecessor[row.parent] = row.ref
        }

        for row in new.records {
            guard let prior = previous[row.ref] else { continue }
            var changes = CompactNotation.fieldOrder.compactMap { key -> String? in
                guard prior.fields[key] != row.fields[key] else { return nil }
                if key == "value", prior.fields["more"] == nil, let old = prior.fields[key], let new = row.fields[key],
                   let append = CompactNotation.appendedValue(from: old, to: new) { return append }
                return CompactNotation.field(key, row.fields[key])
            }
            if moves.contains(row.ref), let placement = position(row, after: after[row.ref], prior: prior) { changes.append(placement) }
            if !changes.isEmpty { lines.append("~" + CompactNotation.atom(row.ref) + " " + changes.joined(separator: " ")) }
        }
        let header = CompactNotation.atom(new.lane) + " " + CompactNotation.atom(old.revision) + ">" + CompactNotation.atom(new.revision)
        let text = ([header] + lines).joined(separator: "\n")
        guard text.utf8.count <= fullText.utf8.count && CompactNotation.estimate(text) <= new.budget.maxEstimatedTokens
        else { return .reset("size") }
        return .delta(text)
    }
}
