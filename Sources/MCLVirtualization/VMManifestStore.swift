import CryptoKit
import Darwin
import Foundation
import MCLContracts

public struct VMManifest: Codable, Sendable, Equatable {
    public var id: String
    public var label: String
    public var backend = "virtualization"
    public var cpuCount = 4
    public var memoryMiB = 8192
    public var diskGiB = 64
    public var displayWidth = 1440
    public var displayHeight = 900
    public var vsockPort: UInt32 = 5120
    public var pairedGuestPublicKeyBase64: String?
    public var state: VMLifecycleState = .stopped
    public var savedStateDigest: String?
    public var savedConfigurationDigest: String?
    public var createdAt = Date()
    public var macOSVersion: String?
    public var iCloudEnrolled = false
    public var networkMAC: String?

    public init(id: String, label: String? = nil) {
        self.id = id
        self.label = label ?? id
    }

    func validate() throws {
        try VMManifestStore.validateID(id)
        guard (1...1024).contains(cpuCount), (1...4_194_304).contains(memoryMiB),
              (1...1_048_576).contains(diskGiB), (1...16_384).contains(displayWidth),
              (1...16_384).contains(displayHeight), vsockPort > 1023, vsockPort != UInt32.max,
              backend == "virtualization" else { throw MCLError(code: .invalidRequest, message: "Invalid VM configuration") }
    }
}

public struct VMPaths: Sendable {
    public let directory: URL
    public var manifest: URL { directory.appendingPathComponent("manifest.json") }
    public var disk: URL { directory.appendingPathComponent("disk.img") }
    public var auxiliary: URL { directory.appendingPathComponent("aux.img") }
    public var hardware: URL { directory.appendingPathComponent("hardware-model.bin") }
    public var identifier: URL { directory.appendingPathComponent("machine-id.bin") }
    public var saved: URL { directory.appendingPathComponent("saved.vzvmsave") }
    public var hostKey: URL { directory.appendingPathComponent("host-key.bin") }
}

public struct VMAllocation: Sendable, Equatable, Codable {
    public let logicalBytes: Int64
    public let allocatedBytes: Int64
}

func posixFailure(_ operation: String, _ code: Int32 = errno) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: "\(operation): \(String(cString: strerror(code)))"])
}

public final class VMFileLock: Sendable {
    let owner: URL
    private let descriptor: Int32

    init(_ url: URL) throws {
        owner = url
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw posixFailure("open lock") }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { throw MCLError(code: .busy, message: "VM already has a writer", retryable: true) }
            throw posixFailure("flock", code)
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
}

public struct VMManifestStore: Sendable {
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/mac-control-lanes/vms", isDirectory: true)
    }
    public let root: URL

    public init(root: URL = defaultRoot) throws {
        self.root = root.standardizedFileURL
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.requireDirectory(self.root, privateMode: false)
        guard chmod(self.root.path, 0o700) == 0 else { throw posixFailure("protect VM root") }
    }

    public static func validateID(_ id: String) throws {
        guard (1...32).contains(id.utf8.count), let first = id.utf8.first, (97...122).contains(first),
              id.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
            throw MCLError(code: .invalidRequest, message: "Expected a lowercase lane ID, not a path")
        }
    }

    static func requireDirectory(_ url: URL, privateMode: Bool = true) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw posixFailure("read VM directory") }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), !privateMode || info.st_mode & 0o077 == 0 else {
            throw MCLError(code: .permissionDenied, message: "Expected an owned, private, non-symlink directory")
        }
    }

    public func paths(_ id: String) throws -> VMPaths {
        try Self.validateID(id)
        return VMPaths(directory: root.appendingPathComponent(id, isDirectory: true))
    }

    private func lockURL(_ id: String) throws -> URL {
        try Self.validateID(id)
        return root.appendingPathComponent(".\(id).lock")
    }

    public func lock(_ id: String) throws -> VMFileLock { try VMFileLock(lockURL(id)) }
    public func lockDaemon() throws -> VMFileLock { try VMFileLock(root.appendingPathComponent(".supervisor-lock")) }

    private func check(_ lock: VMFileLock, id: String) throws {
        guard lock.owner == (try lockURL(id)) else { throw MCLError(code: .unauthorized, message: "Wrong VM writer lock") }
    }

    public func create(_ manifest: VMManifest, lock: VMFileLock) throws {
        try check(lock, id: manifest.id)
        try manifest.validate()
        let paths = try paths(manifest.id)
        guard mkdir(paths.directory.path, 0o700) == 0 else { throw posixFailure("create VM") }
        do {
            let descriptor = open(paths.disk.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw posixFailure("create disk") }
            defer { close(descriptor) }
            guard ftruncate(descriptor, Int64(manifest.diskGiB) << 30) == 0 else { throw posixFailure("size sparse disk") }
            let key = Curve25519.Signing.PrivateKey()
            try Self.publish(key.rawRepresentation, to: paths.hostKey)
            try Self.publish(key.publicKey.rawRepresentation, to: paths.directory.appendingPathComponent("host-public.key"))
            try save(manifest, lock: lock)
        } catch {
            try? FileManager.default.removeItem(at: paths.directory)
            throw error
        }
    }

    public func load(_ id: String) throws -> VMManifest {
        let paths = try paths(id)
        try Self.requireDirectory(paths.directory)
        let manifest = try JSONDecoder().decode(VMManifest.self, from: Data(contentsOf: paths.manifest))
        guard manifest.id == id else { throw MCLError(code: .invalidRequest, message: "VM directory and manifest disagree") }
        try manifest.validate()
        return manifest
    }

    public func save(_ manifest: VMManifest, lock: VMFileLock) throws {
        try check(lock, id: manifest.id)
        try manifest.validate()
        let paths = try paths(manifest.id)
        try Self.requireDirectory(paths.directory)
        try Self.publish(JSONEncoder().encode(manifest), to: paths.manifest)
    }

    public func listIDs() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter { id in
            guard let paths = try? paths(id), (try? Self.requireDirectory(paths.directory)) != nil else { return false }
            return FileManager.default.fileExists(atPath: paths.manifest.path)
        }.sorted()
    }

    public func delete(_ id: String, lock: VMFileLock) throws {
        try check(lock, id: id)
        let paths = try paths(id)
        try Self.requireDirectory(paths.directory)
        try FileManager.default.removeItem(at: paths.directory)
    }

    public func diskAllocation(_ id: String) throws -> VMAllocation {
        var info = stat()
        guard lstat(try paths(id).disk.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw posixFailure("stat disk") }
        return VMAllocation(logicalBytes: info.st_size, allocatedBytes: info.st_blocks * 512)
    }

    static func publish(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".write-\(UUID())")
        let descriptor = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixFailure("create temporary file") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close(); unlink(temp.path) }
        try file.write(contentsOf: data)
        try file.synchronize()
        try publishFile(temp, to: url)
    }

    static func publishFile(_ temp: URL, to url: URL) throws {
        guard rename(temp.path, url.path) == 0 else { throw posixFailure("publish file") }
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw posixFailure("open parent directory") }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw posixFailure("sync parent directory") }
    }

    static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
