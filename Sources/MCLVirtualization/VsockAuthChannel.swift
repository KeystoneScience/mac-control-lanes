import CryptoKit
import Darwin
import Foundation
import MCLContracts

private func networkBytes<Integer: FixedWidthInteger>(_ value: Integer) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

public final class VMStream: Sendable {
    public let descriptor: Int32

    public init(taking descriptor: Int32, timeoutSeconds: Int = 10) throws {
        guard descriptor >= 0 else { throw posixFailure("open socket") }
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            let error = posixFailure("configure socket"); close(descriptor); throw error
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
    public func invalidate() { shutdown(descriptor, SHUT_RDWR) }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < count {
                let received = recv(descriptor, buffer.baseAddress!.advanced(by: offset), count - offset, 0)
                if received < 0 && errno == EINTR { continue }
                guard received > 0 else { throw posixFailure("receive frame", received == 0 ? ECONNRESET : errno) }
                offset += received
            }
        }
        return data
    }

    public func readPacket(limit: Int) throws -> Data {
        let header = try readExactly(4)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard count > 0, count <= limit else { throw MCLError(code: .invalidRequest, message: "Invalid frame length") }
        return try readExactly(count)
    }

    public func writePacket(_ data: Data, limit: Int) throws {
        guard !data.isEmpty, data.count <= limit, let length = UInt32(exactly: data.count) else {
            throw MCLError(code: .invalidRequest, message: "Invalid frame length")
        }
        let packet = networkBytes(length) + data
        try packet.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let sent = send(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw posixFailure("send frame") }
                offset += sent
            }
        }
    }
}

public enum VsockPeerRole: String, Sendable { case host, guest }

public final class VsockAuthChannel: Sendable {
    public static let maxMessageBytes = 2 * 1024 * 1024
    private let stream: VMStream
    private let outgoing: Direction
    private let incoming: Direction

    private final class Direction: @unchecked Sendable {
        let key: SymmetricKey
        private let lock = NSLock()
        private var sequence: UInt64 = 0

        init(_ key: SymmetricKey) { self.key = key }

        func next<Result>(_ body: (ChaChaPoly.Nonce, Data) throws -> Result) throws -> Result {
            try lock.withLock {
                guard sequence < UInt64.max else { throw MCLError(code: .unauthorized, message: "Session expired") }
                let counter = networkBytes(sequence)
                sequence += 1
                return try body(ChaChaPoly.Nonce(data: Data(repeating: 0, count: 4) + counter), counter)
            }
        }
    }

    private init(stream: VMStream, send: SymmetricKey, receive: SymmetricKey) {
        self.stream = stream
        outgoing = Direction(send)
        incoming = Direction(receive)
    }

    public static func authenticate(stream: VMStream, role: VsockPeerRole, laneID: String,
                                    identity: Curve25519.Signing.PrivateKey, pinnedPeer: Curve25519.Signing.PublicKey) throws -> VsockAuthChannel {
        do {
            try VMManifestStore.validateID(laneID)
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let local = ephemeral.publicKey.rawRepresentation
            let own = identity.publicKey.rawRepresentation
            let peer = pinnedPeer.rawRepresentation
            let isHost = role == .host
            let remote: Data
            if isHost {
                try stream.writePacket(local, limit: 32)
                remote = try stream.readPacket(limit: 32)
            } else {
                remote = try stream.readPacket(limit: 32)
                try stream.writePacket(local, limit: 32)
            }
            let shared = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: remote))
            let transcript = Data("mcl-vsock/1\0\(laneID)\0".utf8) + (isHost ? own + peer + local + remote : peer + own + remote + local)
            let hostProof = Data("host\0".utf8) + transcript
            let guestProof = Data("guest\0".utf8) + transcript
            func verify(_ message: Data) throws {
                let signature = try stream.readPacket(limit: 64)
                guard pinnedPeer.isValidSignature(signature, for: message) else {
                    throw MCLError(code: .unauthorized, message: "Guest/host enrollment does not match this lane")
                }
            }
            if isHost {
                try verify(guestProof)
                try stream.writePacket(identity.signature(for: hostProof), limit: 64)
            } else {
                try stream.writePacket(identity.signature(for: guestProof), limit: 64)
                try verify(hostProof)
            }
            let salt = Data(SHA256.hash(data: transcript))
            func key(_ label: String) -> SymmetricKey {
                shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data(label.utf8), outputByteCount: 32)
            }
            let channel = VsockAuthChannel(stream: stream, send: key(isHost ? "h2g" : "g2h"), receive: key(isHost ? "g2h" : "h2g"))
            let confirmation = Data("authenticated".utf8)
            if isHost {
                guard try channel.open() == confirmation else { throw MCLError(code: .unauthorized, message: "Missing key confirmation") }
            } else { try channel.seal(confirmation) }
            return channel
        } catch { stream.invalidate(); throw error }
    }

    private func seal(_ data: Data) throws {
        try outgoing.next { nonce, counter in
            let box = try ChaChaPoly.seal(data, using: outgoing.key, nonce: nonce, authenticating: counter)
            try stream.writePacket(box.ciphertext + box.tag, limit: Self.maxMessageBytes + 16)
        }
    }

    private func open() throws -> Data {
        try incoming.next { nonce, counter in
            let frame = try stream.readPacket(limit: Self.maxMessageBytes + 16)
            guard frame.count >= 16 else { throw MCLError(code: .invalidRequest, message: "Truncated encrypted frame") }
            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: frame.dropLast(16), tag: frame.suffix(16))
            return try ChaChaPoly.open(box, using: incoming.key, authenticating: counter)
        }
    }

    private static func validateLine(_ line: Data) throws {
        guard line.count <= maxMessageBytes, line.last == 10, !line.dropLast().contains(10),
              let object = try JSONSerialization.jsonObject(with: line) as? [String: Any], object["jsonrpc"] as? String == "2.0" else {
            throw MCLError(code: .invalidRequest, message: "Expected one newline-terminated MCP JSON-RPC object")
        }
    }

    public func sendLine(_ line: Data) throws {
        try Self.validateLine(line)
        do { try seal(line) } catch { stream.invalidate(); throw error }
    }

    public func receiveLine() throws -> Data {
        do { let line = try open(); try Self.validateLine(line); return line } catch { stream.invalidate(); throw error }
    }

    public func close() { stream.invalidate() }
}

public final class GuestVsockListener: Sendable {
    private let listener: VMStream

    public init(port: UInt32 = 5120) throws {
        guard port > 1023 && port < UInt32.max else { throw MCLError(code: .invalidRequest, message: "Invalid guest port") }
        listener = try VMStream(taking: socket(AF_VSOCK, SOCK_STREAM, 0), timeoutSeconds: 0)
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_cid = VMADDR_CID_ANY
        address.svm_port = port
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener.descriptor, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) }
        }
        guard result == 0, listen(listener.descriptor, 8) == 0 else { throw posixFailure("listen on guest vsock") }
    }

    public func accept(laneID: String, identity: Curve25519.Signing.PrivateKey, pinnedHost: Curve25519.Signing.PublicKey,
                       timeoutMilliseconds: Int32 = -1) throws -> VsockAuthChannel {
        if timeoutMilliseconds >= 0 {
            var item = pollfd(fd: listener.descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, timeoutMilliseconds)
            guard ready != 0 else { throw MCLError(code: .timeout, message: "No pending guest connection") }
            guard ready > 0 else { throw posixFailure("poll guest vsock") }
        }
        var address = sockaddr_vm()
        var length = socklen_t(MemoryLayout<sockaddr_vm>.size)
        let descriptor = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listener.descriptor, $0, &length) }
        }
        let stream = try VMStream(taking: descriptor)
        guard address.svm_family == AF_VSOCK, address.svm_cid == VMADDR_CID_HOST else {
            throw MCLError(code: .unauthorized, message: "Expected host vsock peer")
        }
        return try .authenticate(stream: stream, role: .guest, laneID: laneID, identity: identity, pinnedPeer: pinnedHost)
    }
}

func backgroundIO<Result: Sendable>(_ work: @escaping @Sendable () throws -> Result) async throws -> Result {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(with: Swift.Result(catching: work)) }
    }
}

public enum VMChannelSelfTest {
    public static func run() async throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw posixFailure("socketpair") }
        let host = try VMStream(taking: descriptors[0]), guest = try VMStream(taking: descriptors[1])
        let hostKey = Curve25519.Signing.PrivateKey(), guestKey = Curve25519.Signing.PrivateKey()
        let line = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n".utf8)
        async let reply: Void = backgroundIO {
            let channel = try VsockAuthChannel.authenticate(stream: guest, role: .guest, laneID: "self-test", identity: guestKey, pinnedPeer: hostKey.publicKey)
            try channel.sendLine(channel.receiveLine())
        }
        try await backgroundIO {
            let channel = try VsockAuthChannel.authenticate(stream: host, role: .host, laneID: "self-test", identity: hostKey, pinnedPeer: guestKey.publicKey)
            try channel.sendLine(line)
            guard try channel.receiveLine() == line else { throw MCLError(code: .internalError, message: "MCP round trip failed") }
        }
        try await reply
    }
}
