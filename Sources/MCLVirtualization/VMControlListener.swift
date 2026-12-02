import Darwin
import Foundation
import MCLContracts
import Synchronization

public final class VMControlListener: Sendable {
    public let stream: VMStream
    private let lock: VMFileLock
    private let endpoint: URL
    private let identity: Identity
    private let closed = Mutex(false)

    private struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        static func read(_ endpoint: URL) throws -> Self? {
            var info = stat()
            guard lstat(endpoint.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw posixFailure("inspect control socket")
            }
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
                throw MCLError(code: .permissionDenied, message: "Unsafe control socket path")
            }
            return Self(device: info.st_dev, inode: info.st_ino)
        }

        func remove(at endpoint: URL) throws {
            guard try Self.read(endpoint) == self else { return }
            guard unlink(endpoint.path) == 0 else { throw posixFailure("remove control socket") }
        }
    }

    public init(store: VMManifestStore) throws {
        lock = try store.lockDaemon()
        endpoint = store.root.appendingPathComponent(".control.sock")
        if let previous = try Identity.read(endpoint) {
            let probe = try VMStream(taking: socket(AF_UNIX, SOCK_STREAM, 0))
            guard fcntl(probe.descriptor, F_SETFL, O_NONBLOCK) == 0 else { throw posixFailure("configure socket probe") }
            let result = try Self.withAddress(endpoint) { Darwin.connect(probe.descriptor, $0, $1) }
            guard result == -1 && errno == ECONNREFUSED else {
                throw MCLError(code: .busy, message: "Existing control socket is live or could not be verified stale")
            }
            try previous.remove(at: endpoint)
        }
        stream = try VMStream(taking: socket(AF_UNIX, SOCK_STREAM, 0), timeoutSeconds: 0)
        let descriptor = stream.descriptor
        guard try Self.withAddress(endpoint, { Darwin.bind(descriptor, $0, $1) }) == 0 else { throw posixFailure("bind control socket") }
        guard let bound = try Identity.read(endpoint) else { throw posixFailure("locate bound control socket", ENOENT) }
        identity = bound
        guard chmod(endpoint.path, 0o600) == 0, listen(descriptor, 16) == 0 else {
            let error = posixFailure("listen on control socket"); try? bound.remove(at: endpoint); throw error
        }
    }

    public func close() {
        let shouldClose = closed.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
        }
        guard shouldClose else { return }
        stream.invalidate()
        stream.closeNow()
        try? identity.remove(at: endpoint)
        lock.release()
    }

    deinit { close() }

    public static func connect(root: URL) throws -> VMStream {
        let stream = try VMStream(taking: socket(AF_UNIX, SOCK_STREAM, 0), timeoutSeconds: 180)
        let endpoint = root.appendingPathComponent(".control.sock")
        guard try Identity.read(endpoint) != nil else { throw posixFailure("locate control socket", ENOENT) }
        guard try withAddress(endpoint, { Darwin.connect(stream.descriptor, $0, $1) }) == 0 else { throw posixFailure("connect control socket") }
        try checkPeer(stream)
        return stream
    }

    public static func checkPeer(_ stream: VMStream) throws {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(stream.descriptor, &uid, &gid) == 0, uid == geteuid() else {
            throw MCLError(code: .unauthorized, message: "Unexpected control-socket owner")
        }
    }

    private static func withAddress<Value>(_ endpoint: URL, _ use: (UnsafePointer<sockaddr>, socklen_t) -> Value) throws -> Value {
        let name = endpoint.path.utf8CString
        var address = sockaddr_un()
        guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw MCLError(code: .invalidRequest, message: "VM root is too long for a private Unix socket")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        let length = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + name.count
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name.map { UInt8(bitPattern: $0) }) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { use($0, socklen_t(length)) }
        }
    }
}
