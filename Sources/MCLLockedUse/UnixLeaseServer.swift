import Darwin
import Dispatch
import Foundation
import MCLContracts

/// Peer facts captured after code-signature verification succeeded.
public struct PeerIdentity: Equatable, Sendable {
    public enum Role: String, Sendable { case plugin, guardian }
    public let uid: uid_t
    public let gid: gid_t
    public let pid: pid_t
    /// Roles whose verifier accepted this peer. A message is only dispatched for a verified role.
    public let roles: Set<Role>

    public init(uid: uid_t, gid: gid_t, pid: pid_t, roles: Set<Role>) {
        self.uid = uid
        self.gid = gid
        self.pid = pid
        self.roles = roles
    }
}

/// Authenticated `AF_UNIX` stream server for `locked-use.sock`.
///
/// Every accepted connection is verified *before* any byte is read; a peer that no verifier accepts is
/// dropped. Plug-in connections are one request / one reply; guardian connections may exchange frames until
/// idle timeout or EOF. Malformed frames, oversized frames, wrong-role messages and slow handlers all close
/// the connection without a reply, which the plug-in treats as Deny.
public final class UnixLeaseServer: @unchecked Sendable {
    public typealias UnlockHandler = @Sendable (UnlockCheckRequest, PeerIdentity) async -> UnlockDecisionResponse
    public typealias GuardianHandler = @Sendable (GuardianMessage, PeerIdentity) async -> GuardianMessage?

    public enum ServerError: Error, Equatable, Sendable {
        case alreadyRunning, invalidPath, addressInUse, io(Int32)
    }

    public struct Configuration: Sendable {
        public var socketPath: String
        /// Deadline for a plug-in/guardian to deliver its first frame (and for writes).
        public var frameTimeoutMs: Int
        /// Maximum silence on an established guardian connection.
        public var guardianIdleTimeoutMs: Int
        /// Maximum time a handler may take before the connection is dropped (fail closed).
        public var handlerTimeoutMs: Int
        public var maximumConnections: Int

        public init(
            socketPath: String = UnixLeaseServer.systemSocketPath, frameTimeoutMs: Int = 500,
            guardianIdleTimeoutMs: Int = 5000, handlerTimeoutMs: Int = 100, maximumConnections: Int = 8
        ) {
            self.socketPath = socketPath
            self.frameTimeoutMs = frameTimeoutMs
            self.guardianIdleTimeoutMs = guardianIdleTimeoutMs
            self.handlerTimeoutMs = handlerTimeoutMs
            self.maximumConnections = maximumConnections
        }
    }

    public static let systemSocketPath = MCLConstants.lockedUseSystemSocketDir + "/" + MCLConstants.lockedUseSocketName
    public let configuration: Configuration
    private let pluginVerifier: any PeerVerifying
    private let guardianVerifier: any PeerVerifying
    private let onUnlockCheck: UnlockHandler
    private let onGuardianMessage: GuardianHandler
    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "com.mac-control-lanes.locked-use.accept")
    private let connectionQueue = DispatchQueue(label: "com.mac-control-lanes.locked-use.connection", attributes: .concurrent)
    private let connections = DispatchGroup()
    private var source: DispatchSourceRead?
    private var activeConnections: Set<Int32> = []
    private var boundInode: (dev: dev_t, ino: ino_t)?

    public init(
        configuration: Configuration, pluginVerifier: any PeerVerifying, guardianVerifier: any PeerVerifying,
        onUnlockCheck: @escaping UnlockHandler, onGuardianMessage: @escaping GuardianHandler
    ) {
        self.configuration = configuration
        self.pluginVerifier = pluginVerifier
        self.guardianVerifier = guardianVerifier
        self.onUnlockCheck = onUnlockCheck
        self.onGuardianMessage = onGuardianMessage
    }

    /// One verifier for both roles (tests / single-identity deployments).
    public convenience init(
        socketPath: String, verifier: any PeerVerifying,
        onUnlockCheck: @escaping UnlockHandler, onGuardianMessage: @escaping GuardianHandler
    ) {
        self.init(
            configuration: .init(socketPath: socketPath), pluginVerifier: verifier, guardianVerifier: verifier,
            onUnlockCheck: onUnlockCheck, onGuardianMessage: onGuardianMessage
        )
    }

    deinit { stop() }

    public var isRunning: Bool { lock.withLock { source != nil } }

    public func start() throws {
        try lock.withLock {
            guard source == nil else { throw ServerError.alreadyRunning }
            let path = configuration.socketPath
            let name = (path as NSString).lastPathComponent
            guard path.hasPrefix("/"), !path.split(separator: "/").contains(".."), !name.isEmpty, name != "/"
            else { throw ServerError.invalidPath }
            var address = try LockedUseSocket.address(for: path)
            try PrivateDirectory(url: URL(fileURLWithPath: (path as NSString).deletingLastPathComponent)).ensure()
            try removeStaleSocket(at: path)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw ServerError.io(errno) }
            var keep = false
            defer { if !keep { _ = close(fd) } }
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0
            else { throw ServerError.io(errno) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0 else { throw errno == EADDRINUSE ? ServerError.addressInUse : .io(errno) }
            var info = stat()
            guard chmod(path, 0o600) == 0, lstat(path, &info) == 0, listen(fd, 16) == 0 else {
                let failure = errno
                _ = unlink(path)
                throw ServerError.io(failure)
            }
            boundInode = (info.st_dev, info.st_ino)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
            source.setEventHandler { [weak self] in self?.acceptPending(listener: fd) }
            source.setCancelHandler { _ = close(fd) }
            self.source = source
            keep = true
            source.activate()
        }
    }

    /// Stops accepting, wakes every live connection, closes the listener and unlinks our socket file.
    /// (Darwin's `shutdown()` on a listening Unix socket returns `ENOTCONN`, so the listener is only closed.)
    public func stop() {
        let stopped: DispatchSourceRead? = lock.withLock {
            let current = source
            source = nil
            for fd in activeConnections { _ = shutdown(fd, SHUT_RDWR) }
            if current != nil, let inode = boundInode {
                var info = stat()
                if lstat(configuration.socketPath, &info) == 0, info.st_dev == inode.dev, info.st_ino == inode.ino {
                    _ = unlink(configuration.socketPath)
                }
            }
            boundInode = nil
            return current
        }
        guard let stopped else { return }
        stopped.cancel()
        _ = connections.wait(timeout: .now() + .milliseconds(configuration.handlerTimeoutMs + 1000))
    }

    // MARK: - Accept

    private func removeStaleSocket(at path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            guard errno == ENOENT else { throw ServerError.io(errno) }
            return
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw ServerError.addressInUse }
        if let probe = try? LockedUseSocket.connect(path: path, timeoutMs: 50) {
            _ = close(probe)
            throw ServerError.addressInUse
        }
        guard unlink(path) == 0 || errno == ENOENT else { throw ServerError.io(errno) }
    }

    private func acceptPending(listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return  // EAGAIN or listener gone
            }
            let admitted: Bool = lock.withLock {
                guard source != nil, activeConnections.count < configuration.maximumConnections else { return false }
                activeConnections.insert(fd)
                return true
            }
            guard admitted, (try? LockedUseFrameCodec.prepareSocket(fd)) != nil else {
                if admitted { finish(fd) } else { _ = close(fd) }
                continue
            }
            connections.enter()
            connectionQueue.async { [self] in
                defer { connections.leave() }
                serve(fd)
                finish(fd)
            }
        }
    }

    private func finish(_ fd: Int32) {
        lock.withLock { _ = activeConnections.remove(fd) }
        _ = close(fd)
    }

    // MARK: - Connection

    private func identify(_ fd: Int32) -> PeerIdentity? {
        var roles: Set<PeerIdentity.Role> = []
        if (try? pluginVerifier.verify(socket: fd)) != nil { roles.insert(.plugin) }
        if (try? guardianVerifier.verify(socket: fd)) != nil { roles.insert(.guardian) }
        guard !roles.isEmpty else { return nil }
        var uid: uid_t = 0, gid: gid_t = 0
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else { return nil }
        return PeerIdentity(uid: uid, gid: gid, pid: pid, roles: roles)
    }

    private struct Header: Decodable { let version: Int; let kind: String }

    private func serve(_ fd: Int32) {
        guard let peer = identify(fd) else { return }
        var timeout = configuration.frameTimeoutMs
        var isGuardianSession = false
        while true {
            guard let payload = try? LockedUseFrameCodec.readFrame(from: fd, timeoutMs: timeout),
                let header = try? JSONDecoder().decode(Header.self, from: payload),
                header.version == LockedUseWire.version
            else { return }
            if header.kind == UnlockCheckRequest.messageKind {
                guard !isGuardianSession, peer.roles.contains(.plugin),
                    let request = try? JSONDecoder().decode(UnlockCheckRequest.self, from: payload),
                    let decision = run({ [onUnlockCheck] in await onUnlockCheck(request, peer) })
                else { return }
                // Never let a handler bug echo a different nonce or a malformed allow.
                let reply = decision.nonce == request.nonce ? decision : .deny(nonce: request.nonce, reason: "nonce mismatch")
                _ = try? LockedUseFrameCodec.writeFrame(reply, to: fd, timeoutMs: configuration.frameTimeoutMs)
                return
            }
            guard peer.roles.contains(.guardian),
                let message = try? JSONDecoder().decode(GuardianMessage.self, from: payload),
                let reply = run({ [onGuardianMessage] in await onGuardianMessage(message, peer) })
            else { return }
            isGuardianSession = true
            timeout = configuration.guardianIdleTimeoutMs
            if let reply {
                guard (try? LockedUseFrameCodec.writeFrame(reply, to: fd, timeoutMs: configuration.frameTimeoutMs)) != nil
                else { return }
            }
        }
    }

    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        func set(_ value: Value) { lock.withLock { stored = value } }
        var value: Value? { lock.withLock { stored } }
    }

    /// Runs an async handler from this (non-cooperative) connection thread with a hard deadline.
    private func run<Value: Sendable>(_ body: @escaping @Sendable () async -> Value) -> Value? {
        let box = Box<Value>()
        let done = DispatchSemaphore(value: 0)
        let task = Task.detached {
            box.set(await body())
            done.signal()
        }
        guard done.wait(timeout: .now() + .milliseconds(configuration.handlerTimeoutMs)) == .success else {
            task.cancel()
            return nil
        }
        return box.value
    }
}
