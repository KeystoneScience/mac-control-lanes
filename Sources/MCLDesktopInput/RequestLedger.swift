import CryptoKit
import Darwin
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
                    DesktopArgumentNormalizer.normalize(tool: tool, arguments: arguments).filter {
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
        var completedAt: UInt64? = nil
    }
    public enum Admission: Sendable {
        case fresh
        case replay(ActionBatchReceipt)
    }
    private var entries: [Key: Entry] = [:]
    private var active: Set<Key> = []
    private var waiters: [Key: [UUID: CheckedContinuation<ActionBatchReceipt, any Error>]] = [:]
    private let journal: URL?
    private let archive: URL, completedLimit: Int
    private var completedOrder: [Key] = []
    private var sequence: UInt64 = 0
    var residentCompletedCount: Int { completedOrder.count }

    public init(completedLimit: Int = 512) {
        journal = nil
        self.completedLimit = max(1, completedLimit)
        archive = FileManager.default.temporaryDirectory.appendingPathComponent("mcl-ledger-" + UUID().uuidString)
    }

    public init(journal: URL, completedLimit: Int = 512) throws {
        self.journal = journal
        self.completedLimit = max(1, completedLimit)
        archive = journal.appendingPathExtension("completed")
        do { entries = try JSONDecoder().decode([Key: Entry].self, from: Data(contentsOf: journal)) } catch let error
            as CocoaError where error.code == .fileReadNoSuchFile
        {}
        let completed = entries.compactMap { key, entry -> (Key, UInt64)? in
            guard case .completed = entry.state else { return nil }
            return (key, entry.completedAt ?? 0)
        }.sorted { $0.1 < $1.1 }
        sequence = completed.last?.1 ?? 0
        for (key, _) in completed.dropLast(min(self.completedLimit, completed.count)) {
            if let entry = entries[key] {
                try Self.persist(entry, at: Self.archivedURL(key, directory: archive))
                entries.removeValue(forKey: key)
            }
        }
        completedOrder = completed.suffix(self.completedLimit).map(\.0)
        if completed.count > self.completedLimit { try Self.persist(entries, at: journal) }
    }

    deinit { if journal == nil { try? FileManager.default.removeItem(at: archive) } }

    private static func archivedURL(_ key: Key, directory: URL) throws -> URL {
        directory.appendingPathComponent(try InputDigest.hash(.array([
            .string(key.clientID.precomposedStringWithCanonicalMapping),
            .string(key.requestID.precomposedStringWithCanonicalMapping),
        ])))
    }

    private static func persist(_ value: some Encodable, at url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(value)
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var openFD = fd
        var committed = false
        defer {
            if openFD >= 0 { _ = Darwin.close(openFD) }
            if !committed { unlink(temp.path) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(openFD, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }
        guard fsync(openFD) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let closing = openFD
        openFD = -1
        guard Darwin.close(closing) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard rename(temp.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        committed = true
    }

    private func archived(_ key: Key) throws -> Entry? {
        guard journal != nil || sequence >= UInt64(completedLimit) else { return nil }
        do {
            let entry = try JSONDecoder().decode(
                Entry.self, from: Data(contentsOf: Self.archivedURL(key, directory: archive)))
            guard case .completed = entry.state else { throw failure(.outcomeUnknown) }
            return entry
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func store(_ key: Key, _ entry: Entry) throws {
        var next = entries
        next[key] = entry
        let completed = entry.completedAt != nil
        if completed, completedOrder.count >= completedLimit, let oldest = completedOrder.first,
            let cold = next.removeValue(forKey: oldest)
        {
            try Self.persist(cold, at: Self.archivedURL(oldest, directory: archive))
        }
        if let journal { try Self.persist(next, at: journal) }
        entries = next
        if completed {
            if completedOrder.count >= completedLimit { completedOrder.removeFirst() }
            completedOrder.append(key)
        }
    }

    public func admit(_ key: Key, digest: String) async throws -> Admission {
        try Task.checkCancellation()
        if let entry = try entries[key] ?? archived(key) {
            guard entry.digest == digest else { throw failure(.invalidRequest, "requestID has a different intent") }
            if case .completed(let receipt) = entry.state { return .replay(receipt) }
            if active.contains(key) {
                let id = UUID()
                return .replay(
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { waiters[key, default: [:]][id] = $0 }
                    } onCancel: {
                        Task { await self.cancelWaiter(key, id) }
                    })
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

    private func cancelWaiter(_ key: Key, _ id: UUID) {
        waiters[key]?.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    public func markPossible(_ key: Key, pending: ActionBatchReceipt? = nil) throws {
        guard active.contains(key), let entry = entries[key] else { throw failure(.invalidRequest) }
        try store(key, Entry(digest: entry.digest, state: .possiblyDispatched, pending: pending))
    }

    public func finish(_ key: Key, receipt: ActionBatchReceipt) throws {
        guard let entry = entries[key], active.remove(key) != nil else { throw failure(.invalidRequest) }
        let waiting = (waiters.removeValue(forKey: key) ?? [:]).values
        sequence += 1
        do { try store(key, Entry(digest: entry.digest, state: .completed(receipt), completedAt: sequence)) } catch {
            for waiter in waiting { waiter.resume(throwing: failure(.outcomeUnknown)) }
            throw error
        }
        for waiter in waiting { waiter.resume(returning: receipt) }
    }
}
