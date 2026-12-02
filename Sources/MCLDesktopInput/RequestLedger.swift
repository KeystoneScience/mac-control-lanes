import CryptoKit
import Foundation
import MCLContracts

public typealias InputArguments = [String: JSONValue]

func failure(_ code: MCLErrorCode, _ message: String? = nil) -> MCLError {
    MCLError(code: code, message: message ?? code.rawValue)
}

public enum InputDigest {
    public static func intent(tool: String, arguments: InputArguments) throws -> String {
        try hash(
            .object([
                "tool": .string(tool),
                "args": .object(
                    arguments.filter {
                        $0.key != "requestID" && $0.key != "foregroundGrant"
                    }),
            ]))
    }

    static func hash(_ value: JSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }
}

public actor RequestLedger {
    public struct Key: Codable, Hashable, Sendable {
        let clientID: String
        let requestID: String
        public init(clientID: String, requestID: String) {
            self.clientID = clientID
            self.requestID = requestID
        }
    }

    public enum State: Codable, Sendable {
        case admitted, possiblyDispatched
        case completed(ActionBatchReceipt)
    }

    struct Entry: Codable {
        let digest: String
        let state: State
        var pending: ActionBatchReceipt? = nil
    }
    public enum Admission: Sendable {
        case fresh
        case replay(ActionBatchReceipt)
    }
    private var entries: [Key: Entry] = [:]
    private var active: Set<Key> = []
    private var waiters: [Key: [CheckedContinuation<ActionBatchReceipt, any Error>]] = [:]
    private let journal: URL?

    public init() { journal = nil }

    public init(journal: URL) throws {
        self.journal = journal
        do { entries = try JSONDecoder().decode([Key: Entry].self, from: Data(contentsOf: journal)) } catch let error
            as CocoaError where error.code == .fileReadNoSuchFile
        {}
    }

    private func store(_ key: Key, _ entry: Entry) throws {
        var next = entries
        next[key] = entry
        if let journal {
            try FileManager.default.createDirectory(
                at: journal.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(next).write(to: journal, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
            let file = try FileHandle(forWritingTo: journal)
            defer { try? file.close() }
            try file.synchronize()
        }
        entries = next
    }

    public func admit(_ key: Key, digest: String) async throws -> Admission {
        if let entry = entries[key] {
            guard entry.digest == digest else { throw failure(.invalidRequest, "requestID has a different intent") }
            if case .completed(let receipt) = entry.state { return .replay(receipt) }
            if active.contains(key) {
                return .replay(try await withCheckedThrowingContinuation { waiters[key, default: []].append($0) })
            }
            if case .possiblyDispatched = entry.state {
                if let pending = entry.pending { return .replay(pending) }
                throw failure(.outcomeUnknown, "possible dispatch; reconcile only")
            }
        }
        try store(key, Entry(digest: digest, state: .admitted))
        active.insert(key)
        return .fresh
    }

    public func markPossible(_ key: Key, pending: ActionBatchReceipt? = nil) throws {
        guard active.contains(key), let entry = entries[key] else { throw failure(.invalidRequest) }
        try store(key, Entry(digest: entry.digest, state: .possiblyDispatched, pending: pending))
    }

    public func finish(_ key: Key, receipt: ActionBatchReceipt) throws {
        guard let entry = entries[key], active.remove(key) != nil else { throw failure(.invalidRequest) }
        let waiting = waiters.removeValue(forKey: key) ?? []
        do { try store(key, Entry(digest: entry.digest, state: .completed(receipt))) } catch {
            for waiter in waiting { waiter.resume(throwing: failure(.outcomeUnknown)) }
            throw error
        }
        for waiter in waiting { waiter.resume(returning: receipt) }
    }
}
