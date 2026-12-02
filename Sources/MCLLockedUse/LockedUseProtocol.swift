import Darwin
import Foundation

/// Wire contract shared by the broker, the lock-screen guardian and the C authorization plug-in.
///
/// Every frame is a 4-byte big-endian `UInt32` payload length followed by exactly that many bytes of
/// UTF-8 JSON. Empty frames and frames above `maxFrameBytes` are protocol violations.
public enum LockedUseWire {
    public static let version = 1
    public static let maxFrameBytes = 8192
    public static let headerBytes = 4
    /// 16 random bytes rendered as lowercase hex, exactly as the plug-in emits them.
    public static let nonceHexLength = 32

    public static func isValidNonce(_ nonce: String) -> Bool {
        nonce.utf8.count == nonceHexLength && nonce.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    public static func makeNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: nonceHexLength / 2)
        arc4random_buf(&bytes, bytes.count)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Bytes of a validated nonce, so a nonce window can share `LeaseStore`'s `UUID` representation.
    public static func nonceUUID(_ nonce: String) -> UUID? {
        guard isValidNonce(nonce) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(16)
        var index = nonce.utf8.startIndex
        let utf8 = nonce.utf8
        while index != utf8.endIndex {
            let next = utf8.index(after: index)
            guard let byte = UInt8(String(decoding: utf8[index...next], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
            index = utf8.index(after: next)
        }
        return bytes.withUnsafeBytes { raw in
            UUID(uuid: raw.load(as: uuid_t.self))
        }
    }
}

public enum LockedUseProtocolError: Error, Equatable, Sendable {
    case unsupportedVersion
    case unexpectedKind
    case invalidField
}

private enum WireKeys: String, CodingKey {
    case version, kind, nonce, allow, leaseID, expiresAtEpochMs, reason, displayCount, epoch
}

private extension KeyedDecodingContainer where Key == WireKeys {
    func requireHeader(kind expected: Set<String>) throws -> String {
        guard try decode(Int.self, forKey: .version) == LockedUseWire.version else {
            throw LockedUseProtocolError.unsupportedVersion
        }
        let kind = try decode(String.self, forKey: .kind)
        guard expected.contains(kind) else { throw LockedUseProtocolError.unexpectedKind }
        return kind
    }

    func boundedString(_ key: WireKeys, limit: Int = 256) throws -> String? {
        guard let value = try decodeIfPresent(String.self, forKey: key) else { return nil }
        guard value.utf8.count <= limit else { throw LockedUseProtocolError.invalidField }
        return value
    }
}

/// Plug-in → broker: "is there an unconsumed lease for this unlock evaluation?"
public struct UnlockCheckRequest: Codable, Equatable, Sendable {
    public static let messageKind = "unlock_check"
    public let version: Int
    public let kind: String
    public let nonce: String

    public init(nonce: String) {
        version = LockedUseWire.version
        kind = Self.messageKind
        self.nonce = nonce
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKeys.self)
        version = LockedUseWire.version
        kind = try container.requireHeader(kind: [Self.messageKind])
        nonce = try container.decode(String.self, forKey: .nonce)
        guard LockedUseWire.isValidNonce(nonce) else { throw LockedUseProtocolError.invalidField }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(kind, forKey: .kind)
        try container.encode(nonce, forKey: .nonce)
    }
}

/// Broker → plug-in. The plug-in allows only when `allow == true` and `nonce` equals the nonce it sent.
public struct UnlockDecisionResponse: Codable, Equatable, Sendable {
    public static let messageKind = "unlock_decision"
    public let version: Int
    public let kind: String
    public let allow: Bool
    public let nonce: String
    public let leaseID: String?
    public let expiresAtEpochMs: Int64?
    public let reason: String?

    public init(allow: Bool, nonce: String, leaseID: String? = nil, expiresAtEpochMs: Int64? = nil, reason: String? = nil) {
        version = LockedUseWire.version
        kind = Self.messageKind
        self.allow = allow
        self.nonce = nonce
        self.leaseID = leaseID
        self.expiresAtEpochMs = expiresAtEpochMs
        self.reason = reason
    }

    public static func deny(nonce: String, reason: String) -> Self {
        Self(allow: false, nonce: nonce, reason: reason)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKeys.self)
        version = LockedUseWire.version
        kind = try container.requireHeader(kind: [Self.messageKind])
        allow = try container.decode(Bool.self, forKey: .allow)
        nonce = try container.decode(String.self, forKey: .nonce)
        leaseID = try container.boundedString(.leaseID)
        expiresAtEpochMs = try container.decodeIfPresent(Int64.self, forKey: .expiresAtEpochMs)
        reason = try container.boundedString(.reason, limit: 1024)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(kind, forKey: .kind)
        try container.encode(allow, forKey: .allow)
        try container.encode(nonce, forKey: .nonce)
        try container.encodeIfPresent(leaseID, forKey: .leaseID)
        try container.encodeIfPresent(expiresAtEpochMs, forKey: .expiresAtEpochMs)
        try container.encodeIfPresent(reason, forKey: .reason)
    }
}

/// Guardian ↔ broker control message.
public struct GuardianMessage: Codable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case guardianReady = "guardian_ready"
        case hidLatch = "hid_latch"
        case relock
        case heartbeat
        case ack
    }

    public static let allowedKinds = Set(Kind.allCases.map(\.rawValue))
    public let version: Int
    public let kind: String
    public let leaseID: String?
    public let displayCount: Int?
    public let reason: String?
    public let epoch: UInt64?

    public init(kind: Kind, leaseID: String? = nil, displayCount: Int? = nil, reason: String? = nil, epoch: UInt64? = nil) {
        version = LockedUseWire.version
        self.kind = kind.rawValue
        self.leaseID = leaseID
        self.displayCount = displayCount
        self.reason = reason
        self.epoch = epoch
    }

    public var typedKind: Kind? { Kind(rawValue: kind) }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKeys.self)
        version = LockedUseWire.version
        kind = try container.requireHeader(kind: Self.allowedKinds)
        leaseID = try container.boundedString(.leaseID)
        displayCount = try container.decodeIfPresent(Int.self, forKey: .displayCount)
        if let displayCount, !(0...64).contains(displayCount) { throw LockedUseProtocolError.invalidField }
        reason = try container.boundedString(.reason, limit: 1024)
        epoch = try container.decodeIfPresent(UInt64.self, forKey: .epoch)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(leaseID, forKey: .leaseID)
        try container.encodeIfPresent(displayCount, forKey: .displayCount)
        try container.encodeIfPresent(reason, forKey: .reason)
        try container.encodeIfPresent(epoch, forKey: .epoch)
    }
}

public enum LockedUseFrameError: Error, Equatable, Sendable {
    case emptyFrame
    case frameTooLarge(Int)
    case truncated
    case timedOut
    case closed
    case io(Int32)
}

/// Length-prefixed JSON framing plus bounded, signal-safe blocking fd helpers.
public enum LockedUseFrameCodec {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// Returns the full frame (header + payload).
    public static func encode<Message: Encodable>(_ message: Message) throws -> Data {
        try frame(payload: encoder.encode(message))
    }

    public static func frame(payload: Data) throws -> Data {
        guard !payload.isEmpty else { throw LockedUseFrameError.emptyFrame }
        guard payload.count <= LockedUseWire.maxFrameBytes else { throw LockedUseFrameError.frameTooLarge(payload.count) }
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: LockedUseWire.headerBytes)
        frame.append(payload)
        return frame
    }

    /// Validates a complete frame and returns its payload.
    public static func decode(_ frame: Data) throws -> Data {
        guard frame.count >= LockedUseWire.headerBytes else { throw LockedUseFrameError.truncated }
        let length = try payloadLength(frame.prefix(LockedUseWire.headerBytes))
        guard frame.count - LockedUseWire.headerBytes == length else { throw LockedUseFrameError.truncated }
        return Data(frame.dropFirst(LockedUseWire.headerBytes))
    }

    public static func decode<Message: Decodable>(_ type: Message.Type, from frame: Data) throws -> Message {
        try JSONDecoder().decode(type, from: decode(frame))
    }

    static func payloadLength(_ header: Data) throws -> Int {
        guard header.count == LockedUseWire.headerBytes else { throw LockedUseFrameError.truncated }
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0 else { throw LockedUseFrameError.emptyFrame }
        guard length <= LockedUseWire.maxFrameBytes else { throw LockedUseFrameError.frameTooLarge(length) }
        return length
    }

    // MARK: - Blocking fd helpers (poll + O_NONBLOCK, never raises SIGPIPE)

    public static func writeFrame<Message: Encodable>(_ message: Message, to fd: Int32, timeoutMs: Int) throws {
        try writeAll(encode(message), to: fd, deadline: Deadline(milliseconds: timeoutMs))
    }

    /// Reads one frame and returns its payload.
    public static func readFrame(from fd: Int32, timeoutMs: Int) throws -> Data {
        let deadline = Deadline(milliseconds: timeoutMs)
        let header = try readExactly(LockedUseWire.headerBytes, from: fd, deadline: deadline, atBoundary: true)
        return try readExactly(payloadLength(header), from: fd, deadline: deadline, atBoundary: false)
    }

    public static func readMessage<Message: Decodable>(_ type: Message.Type, from fd: Int32, timeoutMs: Int) throws -> Message {
        try JSONDecoder().decode(type, from: readFrame(from: fd, timeoutMs: timeoutMs))
    }

    /// Puts a socket into the mode every helper above expects.
    public static func prepareSocket(_ fd: Int32) throws {
        var one: Int32 = 1
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw LockedUseFrameError.io(errno) }
    }

    struct Deadline {
        let end: UInt64
        init(milliseconds: Int) {
            end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(max(0, milliseconds)) * 1_000_000
        }
        var remainingMilliseconds: Int32 {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard now < end else { return 0 }
            return Int32(clamping: (end - now + 999_999) / 1_000_000)
        }
    }

    private static func wait(_ fd: Int32, for events: Int16, deadline: Deadline) throws {
        while true {
            let remaining = deadline.remainingMilliseconds
            guard remaining > 0 else { throw LockedUseFrameError.timedOut }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, remaining)
            if result < 0 {
                if errno == EINTR { continue }
                throw LockedUseFrameError.io(errno)
            }
            if result == 0 { throw LockedUseFrameError.timedOut }
            if descriptor.revents & Int16(POLLNVAL) != 0 { throw LockedUseFrameError.io(EBADF) }
            return
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32, deadline: Deadline) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = send(fd, base.advanced(by: offset), buffer.count - offset, MSG_NOSIGNAL)
                if count > 0 { offset += count; continue }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && errno == EAGAIN { try wait(fd, for: Int16(POLLOUT), deadline: deadline); continue }
                if count < 0 && (errno == EPIPE || errno == ECONNRESET) { throw LockedUseFrameError.closed }
                throw LockedUseFrameError.io(count < 0 ? errno : EIO)
            }
        }
    }

    private static func readExactly(_ length: Int, from fd: Int32, deadline: Deadline, atBoundary: Bool) throws -> Data {
        var data = Data(count: length)
        var offset = 0
        try data.withUnsafeMutableBytes { buffer in
            let base = buffer.baseAddress!
            while offset < length {
                let count = recv(fd, base.advanced(by: offset), length - offset, 0)
                if count > 0 { offset += count; continue }
                if count == 0 { throw atBoundary && offset == 0 ? LockedUseFrameError.closed : .truncated }
                if errno == EINTR { continue }
                if errno == EAGAIN { try wait(fd, for: Int16(POLLIN), deadline: deadline); continue }
                if errno == ECONNRESET { throw LockedUseFrameError.closed }
                throw LockedUseFrameError.io(errno)
            }
        }
        return data
    }
}

/// Client-side connect helper for the guardian (and tests): nonblocking, CLOEXEC, `SO_NOSIGPIPE`.
public enum LockedUseSocket {
    public static func address(for path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard path.hasPrefix("/"), bytes.count > 1, bytes.count <= MemoryLayout.size(ofValue: address.sun_path)
        else { throw LockedUseFrameError.io(ENAMETOOLONG) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyMemory(from: $0) }
        }
        return address
    }

    public static func connect(path: String, timeoutMs: Int) throws -> Int32 {
        var address = try address(for: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LockedUseFrameError.io(errno) }
        var ok = false
        defer { if !ok { _ = close(fd) } }
        try LockedUseFrameCodec.prepareSocket(fd)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN else { throw LockedUseFrameError.io(errno) }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, Int32(clamping: max(1, timeoutMs))) == 1 else { throw LockedUseFrameError.timedOut }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0
            else { throw LockedUseFrameError.io(error == 0 ? errno : error) }
        }
        ok = true
        return fd
    }
}
