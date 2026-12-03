import Foundation
import MCLContracts

struct Baseline: Equatable {
    let desktop: Bool
    let revision: String
    let generation: UInt64
    let lane: String
    let budget: ProjectionBudget
    let records: [OutlineRecord]
    let complete: Bool
    let rootSummary: String

    init(_ snapshot: SemanticSnapshot, budget: ProjectionBudget, outline: Outline) {
        desktop = snapshot.desktopPresentation == true
        revision = snapshot.revision
        generation = snapshot.generation
        lane = snapshot.laneAlias
        self.budget = budget
        records = outline.records
        complete = outline.complete
        rootSummary = outline.rootSummary
    }

    static func == (left: Self, right: Self) -> Bool {
        left.desktop == right.desktop && left.generation == right.generation && CompactNotation.equal(left.revision, right.revision) &&
        CompactNotation.equal(left.lane, right.lane) && left.budget == right.budget && left.complete == right.complete &&
        left.rootSummary == right.rootSummary && left.records == right.records
    }

    var cost: Int {
        records.reduce(768 + revision.utf8.count + lane.utf8.count + rootSummary.utf8.count) { bytes, row in
            bytes + 160 + row.ref.utf8.count + (row.parent?.utf8.count ?? 0) + row.fields.reduce(0) {
                $0 + 128 + $1.key.utf8.count + $1.value.utf8.count
            }
        }
    }
}

struct ViewCache {
    typealias Key = SemanticScope
    private struct Entry {
        let key: Key
        let view: Baseline
        let cost: Int
        var touched: ContinuousClock.Instant
        var older: String?
        var newer: String?
    }

    private var lanes: [Key: [String]] = [:]
    private var entries: [String: Entry] = [:]
    private var oldest: String?, newest: String?
    private(set) var retainedBytes = 0
    let capacity: Int
    let byteLimit: Int
    let ttl: Duration

    init(capacity: Int = 8, byteLimit: Int = 2 * 1024 * 1024, ttl: Duration = .seconds(300)) {
        self.capacity = capacity; self.byteLimit = byteLimit; self.ttl = ttl
    }

    mutating func expire(at now: ContinuousClock.Instant) {
        while let oldest, let entry = entries[oldest], entry.touched.duration(to: now) >= ttl { remove(oldest) }
    }

    private mutating func remove(_ receipt: String) {
        guard let entry = entries.removeValue(forKey: receipt) else { return }
        if let older = entry.older { entries[older]?.newer = entry.newer } else { oldest = entry.newer }
        if let newer = entry.newer { entries[newer]?.older = entry.older } else { newest = entry.older }
        lanes[entry.key]?.removeAll { $0 == receipt }
        if lanes[entry.key]?.isEmpty == true { lanes.removeValue(forKey: entry.key) }
        retainedBytes -= entry.cost
    }

    private mutating func append(_ receipt: String, _ entry: Entry) {
        entries[receipt] = entry
        entries[receipt]?.older = newest
        entries[receipt]?.newer = nil
        if let newest { entries[newest]?.newer = receipt } else { oldest = receipt }
        newest = receipt
        lanes[entry.key, default: []].append(receipt)
        retainedBytes += entry.cost
    }

    mutating func lookup(_ receipt: String, for key: Key, now: ContinuousClock.Instant) -> Baseline? {
        expire(at: now)
        guard var entry = entries[receipt], entry.key == key else { return nil }
        if newest == receipt { entries[receipt]?.touched = now; return entry.view }
        remove(receipt)
        entry.touched = now
        append(receipt, entry)
        return entry.view
    }

    mutating func store(_ view: Baseline, for key: Key, now: ContinuousClock.Instant) -> String {
        expire(at: now)
        if let existing = lanes[key]?.first(where: { entries[$0]?.view == view }) {
            _ = lookup(existing, for: key, now: now)
            return existing
        }
        let receipt = UUID().uuidString, cost = view.cost + key.client.utf8.count + key.target.utf8.count
        guard capacity > 0, ttl > .zero, cost <= byteLimit else { return receipt }
        if let lane = lanes[key], lane.count >= capacity, let first = lane.first { remove(first) }
        while retainedBytes > byteLimit - cost, let oldest { remove(oldest) }
        append(receipt, Entry(key: key, view: view, cost: cost, touched: now))
        return receipt
    }
}

enum SemanticDiff {
    enum Result { case same, delta(String), reset(String) }

    static func compare(_ old: Baseline, _ new: Baseline, fullBytes: Int) -> Result {
        guard old.generation == new.generation else { return .reset("generation") }
        guard old.desktop == new.desktop, CompactNotation.equal(old.lane, new.lane), old.budget == new.budget else { return .reset("scope") }
        guard old.complete && new.complete else { return .reset("partial") }
        guard old.rootSummary == new.rootSummary else { return .reset("region") }
        if old.records == new.records { return .same }

        let previous = Dictionary(uniqueKeysWithValues: old.records.indices.lazy.map { (old.records[$0].ref, $0) })
        let current = Set(new.records.lazy.map(\.ref))
        let removed = old.records.filter { !current.contains($0.ref) }
        if old.records.contains(where: { row in
            current.contains(row.ref) && row.parent.map { !current.contains($0) } == true
        }) { return .reset("subtree") }

        var text = new.desktop ? "" : CompactNotation.atom(new.lane) + " " + CompactNotation.atom(old.revision) + ">" + CompactNotation.atom(new.revision)
        guard text.utf8.count + removed.count * 3 <= fullBytes else { return .reset("size") }
        func append(_ line: String) -> Bool {
            guard text.utf8.count + 1 + line.utf8.count <= fullBytes else { return false }
            text.append("\n"); text.append(line)
            return true
        }
        for row in removed.sorted(by: { $0.depth > $1.depth }) {
            guard append("-" + CompactNotation.atom(row.ref)) else { return .reset("size") }
        }
        var siblings: [String?: [Int]] = [:], last: [String?: String] = [:], moves: Set<String> = []
        var after: [String: String] = [:]
        for row in new.records {
            after[row.ref] = last.updateValue(row.ref, forKey: row.parent)
            if let index = previous[row.ref] {
                if !CompactNotation.equal(old.records[index].ref, row.ref) { return .reset("identity") }
                if old.records[index].parent == row.parent { siblings[row.parent, default: []].append(index) }
                else { moves.insert(row.ref) }
            }
        }
        func position(_ row: OutlineRecord, after predecessor: String?, prior: OutlineRecord? = nil) -> String? {
            func parent() -> String { "parent=" + (row.parent.map(CompactNotation.atom) ?? "null") }
            if let predecessor {
                let after = "after=" + CompactNotation.atom(predecessor)
                return prior.map { $0.parent != row.parent } == true ? parent() + " " + after : after
            }
            if let prior, prior.parent == row.parent { return "after=null" }
            return prior == nil && row.parent == nil ? nil : parent()
        }

        for positions in siblings.values where !zip(positions, positions.dropFirst()).allSatisfy(<) {
            var tails: [Int] = [], predecessor = Array(repeating: -1, count: positions.count)
            for (index, position) in positions.enumerated() {
                var lower = 0, upper = tails.count
                while lower < upper {
                    let mid = lower + (upper - lower) / 2
                    if positions[tails[mid]] < position { lower = mid + 1 } else { upper = mid }
                }
                if lower > 0 { predecessor[index] = tails[lower - 1] }
                if lower == tails.count { tails.append(index) } else { tails[lower] = index }
            }
            var stable = tails.last ?? -1
            for index in positions.indices.reversed() {
                if index == stable { stable = predecessor[index] }
                else { moves.insert(old.records[positions[index]].ref) }
            }
        }
        var stablePredecessor: [String?: String] = [:]
        for row in new.records where !moves.contains(row.ref) {
            if previous[row.ref] == nil {
                let placement = position(row, after: stablePredecessor[row.parent])
                guard append("+" + row.body + (placement.map { " " + $0 } ?? "")) else { return .reset("size") }
            }
            stablePredecessor[row.parent] = row.ref
        }

        for row in new.records {
            guard let index = previous[row.ref] else { continue }
            let prior = old.records[index]
            if !moves.contains(row.ref) && prior == row { continue }
            var changes = CompactNotation.fieldOrder.compactMap { key -> String? in
                guard !CompactNotation.equal(prior.fields[key], row.fields[key]) else { return nil }
                if key == "value", prior.fields["more"] == nil, let old = prior.fields[key], let new = row.fields[key],
                   let append = CompactNotation.appendedValue(from: old, to: new) { return append }
                return CompactNotation.field(key, row.fields[key])
            }
            if moves.contains(row.ref), let placement = position(row, after: after[row.ref], prior: prior) { changes.append(placement) }
            if !changes.isEmpty, !append("~" + CompactNotation.atom(row.ref) + " " + changes.joined(separator: " ")) { return .reset("size") }
        }
        return .delta(text)
    }
}
