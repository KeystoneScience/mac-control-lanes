import CryptoKit
import Darwin
import Foundation
import MCLContracts

struct PairingLedger: Codable {
    var paused = false
    var clients: [String: UUID] = [:]
    var guestHost: GuestHost?
    struct GuestHost: Codable {
        let digest: String
        let id: UUID
        var revoked: Bool
    }
    var pairedCount: Int { clients.count + (guestHost?.revoked == false ? 1 : 0) }
}

@MainActor
final class PairingStore {
    static let filename = "paired-clients.json"
    static let maximumClients = 256
    let directory: URL
    private let descriptor: Int32

    init(directory: URL) throws {
        self.directory = directory
        guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw Self.storageError }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.storageError }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == geteuid(), metadata.st_mode & 0o7777 == 0o700 else {
            close(fd)
            throw Self.storageError
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw MCLError(code: .busy, message: "Another broker owns the pairing store.")
        }
        descriptor = fd
    }

    deinit { close(descriptor) }

    static func newToken() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }

    nonisolated static func digest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func load() throws -> PairingLedger {
        let fd = openat(descriptor, Self.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            let ledger = PairingLedger()
            try save(ledger)
            return ledger
        }
        guard fd >= 0 else { throw Self.storageError }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == geteuid(), metadata.st_nlink == 1,
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_mode & 0o7777 == 0o600,
              metadata.st_size > 0, metadata.st_size <= 65_536 else { throw Self.storageError }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: 65_537), data.count == Int(metadata.st_size),
              let ledger = try? JSONDecoder().decode(PairingLedger.self, from: data),
              ledger.clients.count <= Self.maximumClients,
              Set(ledger.clients.values).count == ledger.clients.count,
              ledger.clients.keys.allSatisfy({ key in
                  key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
              }) else { throw Self.storageError }
        return ledger
    }

    func save(_ ledger: PairingLedger) throws {
        let temporary = ".pairing-\(UUID().uuidString)"
        let fd = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.storageError }
        defer { close(fd); unlinkat(descriptor, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: JSONEncoder().encode(ledger))
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0,
              renameat(descriptor, temporary, descriptor, Self.filename) == 0, fsync(descriptor) == 0 else { throw Self.storageError }
    }

    private static var storageError: MCLError {
        MCLError(code: .securityUnverified, message: "Cannot verify or update the private pairing store.")
    }
}
