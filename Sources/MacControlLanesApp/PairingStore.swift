import CryptoKit
import Darwin
import Foundation
import MCLContracts

struct PairingLedger: Codable {
    var paused = false
    var clients: [String: UUID] = [:]
    var localCLI: UUID?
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
    private let ownershipLock: Int32

    init(directory: URL) throws {
        self.directory = directory
        let fd = try Self.privateDirectory(directory, createParents: false)
        let lock = openat(fd, ".broker-owner.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        var file = stat()
        guard lock >= 0, fstat(lock, &file) == 0, file.st_uid == geteuid(), file.st_nlink == 1,
              file.st_mode & S_IFMT == S_IFREG, file.st_mode & 0o7777 == 0o600 else {
            if lock >= 0 { close(lock) }; close(fd); throw Self.storageError
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            close(fd)
            throw MCLError(code: .busy, message: "Another broker owns the pairing store.")
        }
        descriptor = fd; ownershipLock = lock
    }

    deinit { close(ownershipLock); close(descriptor) }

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
              ledger.localCLI.map(ledger.clients.values.contains) ?? true,
              Set(ledger.clients.values).count == ledger.clients.count,
              ledger.clients.keys.allSatisfy({ key in
                  key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
              }) else { throw Self.storageError }
        return ledger
    }

    func save(_ ledger: PairingLedger) throws {
        try Self.replace(JSONEncoder().encode(ledger), name: Self.filename, in: descriptor)
    }

    static func installLocalCredential(_ token: String, config: URL) throws {
        let descriptor = try privateDirectory(config.appendingPathComponent("clients", isDirectory: true), createParents: true)
        defer { close(descriptor) }
        try replace(Data((token + "\n").utf8), name: "lanesctl.token", in: descriptor)
    }

    private static func privateDirectory(_ directory: URL, createParents: Bool) throws -> Int32 {
        let path = directory.path
        var parts = path.split(separator: "/").map(String.init)
        guard path.hasPrefix("/"), !parts.isEmpty, !path.utf8.contains(0), !parts.contains(".."), !parts.contains(".") else { throw storageError }
        if parts.first == "tmp" || parts.first == "var" { parts.insert("private", at: 0) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = open("/", flags)
        guard parent >= 0 else { throw storageError }
        defer { if parent >= 0 { close(parent) } }
        for (index, part) in parts.enumerated() {
            if createParents || index == parts.count - 1 {
                if mkdirat(parent, part, 0o700) != 0, errno != EEXIST { throw storageError }
            }
            let child = openat(parent, part, flags)
            guard child >= 0 else { throw storageError }
            close(parent); parent = child
            var info = stat()
            guard fstat(parent, &info) == 0, info.st_uid == geteuid() || info.st_uid == 0,
                  info.st_mode & 0o022 == 0 || (info.st_uid == 0 && info.st_mode & S_ISVTX != 0) else { throw storageError }
        }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw storageError }
        let result = parent; parent = -1
        return result
    }

    private static func replace(_ data: Data, name: String, in descriptor: Int32) throws {
        let temporary = ".pairing-\(UUID().uuidString)"
        let fd = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.storageError }
        defer { close(fd); unlinkat(descriptor, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0,
              renameat(descriptor, temporary, descriptor, name) == 0, fsync(descriptor) == 0 else { throw Self.storageError }
    }

    private static var storageError: MCLError {
        MCLError(code: .securityUnverified, message: "Cannot verify or update the private pairing store.")
    }
}
