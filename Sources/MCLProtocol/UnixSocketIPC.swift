import Darwin
import Foundation
import MCLContracts

public enum UnixSocketIPC {
    public static let maxFrameBytes = MCPStdioServer.maxFrameBytes
    public static let maxHelloBytes = 8192

    public static func socketPath(temporaryDirectory: String = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp", name: String = "broker.sock") throws -> String {
        guard validPart(name) else { throw invalidPath() }
        let base = temporaryDirectory.drop(whileTrailing: "/")
        guard base.hasPrefix("/") else { throw invalidPath() }
        let suffix = "/mcl-\(geteuid())/\(name)"
        let preferred = base + suffix
        let path = preferred.utf8.count <= MCLConstants.maxSocketPathBytes ? preferred : "/tmp" + suffix
        _ = try address(path)
        try verifyDirectory(for: path, create: true)
        return path
    }

    fileprivate static func verifyDirectory(for path: String, create: Bool) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0), !path.hasSuffix("/") else { throw invalidPath() }
        var parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts.allSatisfy(validPart) else { throw invalidPath() }
        parts.removeLast()
        if ["tmp", "var"].contains(parts.first) { parts.insert("private", at: 0) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = Darwin.open("/", flags)
        guard parent >= 0 else { throw systemFailure("open root") }; defer { Darwin.close(parent) }
        for (index, part) in parts.enumerated() {
            let last = index == parts.count - 1
            if last && create && mkdirat(parent, part, 0o700) != 0 && errno != EEXIST { throw systemFailure("create IPC directory") }
            let child = openat(parent, part, flags)
            guard child >= 0 else { throw invalidPath() }
            Darwin.close(parent); parent = child
            var info = stat()
            guard fstat(child, &info) == 0 else { throw systemFailure("inspect IPC directory") }
            if last {
                guard info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw invalidPath() }
            } else {
                guard info.st_uid == 0 || info.st_uid == geteuid(), info.st_mode & 0o022 == 0 || info.st_mode & 0o1000 != 0 else { throw invalidPath() }
            }
        }
    }

    fileprivate static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, !bytes.contains(0), bytes.count <= MCLConstants.maxSocketPathBytes,
              bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw invalidPath() }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return addr
    }

    private static func validPart(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }
    private static func invalidPath() -> MCLError { .init(code: .invalidRequest, message: "Invalid or unsafe private IPC path.") }
}

public final class UnixSocketServer: Sendable {
    public let path: String
    private let listener: SocketFD
    private let identity: stat
    public typealias Authenticate = @Sendable (_ clientID: String, _ token: String, _ requestedLane: String?, _ requestedSurface: MCPSurface?) -> Bool
    private let authenticate: Authenticate
    private let queue = DispatchQueue(label: "mcl.socket.accept")

    public convenience init(path: String, tokens: [String: String]) throws {
        guard !tokens.isEmpty, tokens.allSatisfy({ validIdentity($0.key) && validToken($0.value) }) else { throw unauthorized() }
        try self.init(path: path) { client, supplied, _, _ in tokens[client].map { equalSecret($0, supplied) } ?? false }
    }

    public init(path: String, authenticate: @escaping Authenticate) throws {
        let addr = try UnixSocketIPC.address(path)
        try UnixSocketIPC.verifyDirectory(for: path, create: false)
        let fd = try SocketFD.new()
        var info = stat()
        try fd.use { descriptor in
            try withAddress(addr) { pointer, size in
                guard Darwin.bind(descriptor, pointer, size) == 0 else { throw systemFailure("bind") }
            }
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw unauthorized() }
            guard Darwin.listen(descriptor, 32) == 0 else {
                let error = systemFailure("listen"); unlinkIfOwned(path, info); throw error
            }
        }
        self.path = path; self.authenticate = authenticate; listener = fd; identity = info
    }

    public func accept() async throws -> UnixSocketConnection {
        let cancellation = AcceptCancellation()
        let fd = try await withTaskCancellationHandler {
            try await offload(queue) { [listener] in
                try listener.use { descriptor in
                    while true {
                        try listener.wait(descriptor, event: Int16(POLLIN), deadline: nil, cancellation: cancellation)
                        let client = Darwin.accept(descriptor, nil, nil)
                        if client >= 0 { return try SocketFD(adopting: client) }
                        if errno != EAGAIN && errno != EINTR && errno != ECONNABORTED { throw systemFailure("accept") }
                    }
                }
            }
        } onCancel: { cancellation.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await offload(.global(qos: .utility)) { [authenticate] in
                    try fd.use { descriptor in
                        let uid = try peerUID(descriptor)
                        let deadline = after(seconds: 5)
                        do {
                            guard let hello = try fd.readJSON(descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline)?.objectValue,
                                  hello.keys.allSatisfy({ ["type", "clientID", "token", "lane", "surface"].contains($0) }),
                                  hello["type"] == .string("hello"), let client = hello["clientID"]?.stringValue, validIdentity(client),
                                  let supplied = hello["token"]?.stringValue, validToken(supplied),
                                  hello["lane"].map({ $0.stringValue.map(validIdentity) == true }) ?? true,
                                  hello["surface"].map({ $0.stringValue.flatMap(MCPSurface.init) != nil }) ?? true else { throw unauthorized() }
                            let lane = hello["lane"]?.stringValue, surface = hello["surface"]?.stringValue.flatMap(MCPSurface.init)
                            guard authenticate(client, supplied, lane, surface) else { throw unauthorized() }
                            try fd.writeJSON(.object(["ok": .bool(true)]), descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline)
                            return UnixSocketConnection(fd, client, uid, lane, surface)
                        } catch {
                            try? fd.writeJSON(.object(["ok": .bool(false), "error": .string("unauthorized")]), descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline)
                            throw unauthorized()
                        }
                    }
                }
            } onCancel: { fd.close() }
        } catch { fd.close(); throw error }
    }

    public func close() { if listener.close() { unlinkIfOwned(path, identity) } }
    deinit { close() }
}

public enum UnixSocketClient {
    public static func connect(path: String, clientID: String, token: String, lane: String? = nil, surface: MCPSurface? = nil) async throws -> UnixSocketConnection {
        guard validIdentity(clientID), validToken(token), lane.map(validIdentity) ?? true else { throw unauthorized() }
        let addr = try UnixSocketIPC.address(path)
        try UnixSocketIPC.verifyDirectory(for: path, create: false)
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw unauthorized() }
        let fd = try SocketFD.new()
        return try await withTaskCancellationHandler {
            try await offload(.global(qos: .utility)) {
                try fd.use { descriptor in
                    let deadline = after(seconds: 5)
                    try withAddress(addr) { pointer, size in
                        if Darwin.connect(descriptor, pointer, size) != 0 {
                            guard errno == EINPROGRESS || errno == EINTR else { throw systemFailure("connect") }
                            try fd.wait(descriptor, event: Int16(POLLOUT), deadline: deadline)
                            var error: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { throw systemFailure("connect", error) }
                        }
                    }
                    let uid = try peerUID(descriptor)
                    var hello: [String: JSONValue] = ["type": .string("hello"), "clientID": .string(clientID), "token": .string(token)]
                    if let lane { hello["lane"] = .string(lane) }; if let surface { hello["surface"] = .string(surface.rawValue) }
                    try fd.writeJSON(.object(hello), descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline)
                    guard try fd.readJSON(descriptor, limit: UnixSocketIPC.maxHelloBytes, deadline: deadline) == .object(["ok": .bool(true)]) else { throw unauthorized() }
                    return UnixSocketConnection(fd, clientID, uid, lane, surface)
                }
            }
        } onCancel: { fd.close() }
    }
}

public final class UnixSocketConnection: Sendable {
    public let clientID: String, peerUID: uid_t, requestedLane: String?, requestedSurface: MCPSurface?
    private let fd: SocketFD
    private let reader = DispatchQueue(label: "mcl.socket.read"), writer = DispatchQueue(label: "mcl.socket.write")

    fileprivate init(_ fd: SocketFD, _ clientID: String, _ peerUID: uid_t, _ lane: String?, _ surface: MCPSurface?) {
        self.fd = fd; self.clientID = clientID; self.peerUID = peerUID; requestedLane = lane; requestedSurface = surface
    }
    public func send(_ value: JSONValue) async throws {
        try await perform(writer) { [fd] in try fd.writeJSON(value, $0, limit: UnixSocketIPC.maxFrameBytes, deadline: after(seconds: 30)) }
    }
    public func receive() async throws -> JSONValue? {
        try await perform(reader) { [fd] in try fd.readJSON($0, limit: UnixSocketIPC.maxFrameBytes, deadline: nil) }
    }
    private func perform<T: Sendable>(_ queue: DispatchQueue, _ body: @escaping @Sendable (Int32) throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let result = try await offload(queue) { [fd] in try fd.use(body) }
                try Task.checkCancellation(); return result
            } catch { close(); try Task.checkCancellation(); throw error }
        } onCancel: { self.close() }
    }
    public func close() { fd.close() }
    deinit { close() }
}

private final class SocketFD: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    static func new() throws -> SocketFD {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw systemFailure("socket") }
        return try SocketFD(adopting: descriptor)
    }
    init(adopting descriptor: Int32) throws {
        self.descriptor = -1
        var enabled: Int32 = 1
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else {
            let error = systemFailure("configure socket"); Darwin.close(descriptor); throw error
        }
        self.descriptor = descriptor
    }
    func use<T>(_ body: (Int32) throws -> T) throws -> T {
        let copy = try lock.withLock {
            guard descriptor >= 0 else { throw disconnected() }
            let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw systemFailure("duplicate socket") }; return copy
        }
        defer { Darwin.close(copy) }; return try body(copy)
    }
    @discardableResult func close() -> Bool {
        lock.withLock {
            guard descriptor >= 0 else { return false }
            Darwin.shutdown(descriptor, SHUT_RDWR); Darwin.close(descriptor); descriptor = -1
            return true
        }
    }
    deinit { close() }

    func wait(_ descriptor: Int32, event: Int16, deadline: UInt64?, cancellation: AcceptCancellation? = nil) throws {
        var pollfd = pollfd(fd: descriptor, events: event, revents: 0)
        while true {
            if cancellation?.cancelled == true { throw CancellationError() }
            guard !lock.withLock({ self.descriptor < 0 }) else { throw disconnected() }
            let now = DispatchTime.now().uptimeNanoseconds
            if let deadline, now >= deadline { throw MCLError(code: .timeout, message: "IPC timed out.") }
            let ms = deadline.map { Int32(min(200, ($0 - now) / 1_000_000 + 1)) } ?? 200
            let result = Darwin.poll(&pollfd, 1, ms)
            if result > 0 { return }; if result < 0 && errno != EINTR { throw systemFailure("poll") }
        }
    }

    func readJSON(_ descriptor: Int32, limit: Int, deadline: UInt64?) throws -> JSONValue? {
        guard let prefix = try read(4, descriptor, eof: true, deadline: deadline) else { return nil }
        let length = prefix.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...limit).contains(length) else { throw framingError() }
        guard let data = try read(length, descriptor, eof: false, deadline: deadline), let value = WireJSON.decode(data) else { throw framingError() }
        return value
    }
    private func read(_ count: Int, _ fd: Int32, eof: Bool, deadline: UInt64?) throws -> Data? {
        var data = Data(count: count)
        let complete = try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
            var offset = 0
            while offset < count {
                try wait(fd, event: Int16(POLLIN), deadline: deadline)
                let result = Darwin.recv(fd, buffer.baseAddress!.advanced(by: offset), count - offset, 0)
                if result > 0 { offset += result }
                else if result == 0 { if eof && offset == 0 { return false }; throw framingError() }
                else if errno != EINTR && errno != EAGAIN { throw systemFailure("receive") }
            }
            return true
        }
        return complete ? data : nil
    }
    func writeJSON(_ value: JSONValue, _ descriptor: Int32, limit: Int, deadline: UInt64?) throws {
        let data = try JSONEncoder().encode(value)
        guard (1...limit).contains(data.count) else { throw framingError() }
        var length = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }; frame.append(data)
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(descriptor, event: Int16(POLLOUT), deadline: deadline)
                let result = Darwin.send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if result > 0 { offset += result }
                else if result == 0 { throw disconnected() }
                else if errno != EAGAIN && errno != EINTR { throw systemFailure("send") }
            }
        }
    }
}

private final class AcceptCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var cancelled: Bool { lock.withLock { flag } }
    func cancel() { lock.withLock { flag = true } }
}

private func withAddress<T>(_ addr: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) rethrows -> T {
    try withUnsafePointer(to: addr) { try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(addr.sun_len)) } }
}
private func after(seconds: UInt64) -> UInt64 { DispatchTime.now().uptimeNanoseconds + seconds * 1_000_000_000 }
private func peerUID(_ fd: Int32) throws -> uid_t {
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw unauthorized() }; return uid
}
private func validIdentity(_ value: String) -> Bool { (1...256).contains(value.utf8.count) && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }
private func validToken(_ value: String) -> Bool { (1...1024).contains(value.utf8.count) }
private func equalSecret(_ left: String, _ right: String) -> Bool {
    let lhs = Array(left.utf8), rhs = Array(right.utf8)
    var diff = lhs.count ^ rhs.count
    for index in 0..<max(lhs.count, rhs.count) { diff |= Int((index < lhs.count ? lhs[index] : 0) ^ (index < rhs.count ? rhs[index] : 0)) }
    return diff == 0
}
private func unlinkIfOwned(_ path: String, _ identity: stat) {
    var current = stat()
    if lstat(path, &current) == 0, current.st_dev == identity.st_dev, current.st_ino == identity.st_ino, current.st_mode & S_IFMT == S_IFSOCK {
        Darwin.unlink(path)
    }
}
private func offload<T: Sendable>(_ queue: DispatchQueue, _ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in queue.async { continuation.resume(with: Result(catching: operation)) } }
}
private func disconnected() -> MCLError { .init(code: .brokerUnavailable, message: "IPC disconnected.") }
private func framingError() -> MCLError { .init(code: .invalidRequest, message: "Invalid or incomplete IPC frame.") }
private func unauthorized() -> MCLError { .init(code: .unauthorized, message: "IPC authentication failed.") }
private func systemFailure(_ operation: String, _ code: Int32 = errno) -> MCLError {
    .init(code: .brokerUnavailable, message: "IPC \(operation) failed (errno \(code)).")
}
private extension String {
    func drop(whileTrailing char: Character) -> String { String(reversed().drop(while: { $0 == char }).reversed()) }
}
