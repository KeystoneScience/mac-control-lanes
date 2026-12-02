import Foundation

public struct LeaseStore: Sendable {
    public struct State: Sendable, Equatable, Codable {
        public var enabled: Bool
        public var pausedUntilManualUnlock: Bool
        public var hostEpoch: UUID
        public var lastRelockReason: String?
        public private(set) var spentNonces: [UUID]

        public init(
            enabled: Bool = false, pausedUntilManualUnlock: Bool = false,
            hostEpoch: UUID = UUID(), lastRelockReason: String? = nil
        ) {
            self.enabled = enabled
            self.pausedUntilManualUnlock = pausedUntilManualUnlock
            self.hostEpoch = hostEpoch
            self.lastRelockReason = lastRelockReason
            self.spentNonces = []
        }

        public mutating func recordSpent(_ nonce: UUID) {
            guard !spentNonces.contains(nonce) else { return }
            if spentNonces.count >= LeaseStore.spentNonceLimit {
                spentNonces.removeFirst(spentNonces.count - LeaseStore.spentNonceLimit + 1)
            }
            spentNonces.append(nonce)
        }
    }

    public enum StoreError: Error { case invalidState }
    public static let spentNonceLimit = 256
    private static let filename = "lease-state.json"
    private let files: PrivateDirectory

    public init(directory: URL) { files = PrivateDirectory(url: directory) }

    private func validate(_ state: State) throws {
        guard state.spentNonces.count <= Self.spentNonceLimit,
            Set(state.spentNonces).count == state.spentNonces.count,
            (state.lastRelockReason?.utf8.count ?? 0) <= 1024
        else { throw StoreError.invalidState }
    }

    public func load() throws -> State? {
        guard let data = try files.read(Self.filename) else { return nil }
        let state = try JSONDecoder().decode(State.self, from: data)
        try validate(state)
        return state
    }

    public func save(_ state: State) throws {
        try validate(state)
        try files.write(JSONEncoder().encode(state), named: Self.filename, replacing: true)
    }
}
