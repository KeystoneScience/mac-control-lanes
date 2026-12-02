import Darwin
import Dispatch
import Foundation
import IOKit.pwr_mgt
import MCLLockedUse
import Testing

// MARK: - Helpers

private struct SameUserVerifier: PeerVerifying {
    func verify(socket: Int32) throws {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(socket, &uid, &gid) == 0, uid == geteuid() else {
            throw PeerCodeSignatureVerifier.VerificationError.wrongUser
        }
    }
}

private struct RejectingVerifier: PeerVerifying {
    func verify(socket: Int32) throws { throw PeerCodeSignatureVerifier.VerificationError.invalidSignature }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var unlockRequests: [UnlockCheckRequest] = []
    private var guardianMessages: [GuardianMessage] = []
    private var identities: [PeerIdentity] = []
    func record(_ request: UnlockCheckRequest, _ peer: PeerIdentity) { lock.withLock { unlockRequests.append(request); identities.append(peer) } }
    func record(_ message: GuardianMessage, _ peer: PeerIdentity) { lock.withLock { guardianMessages.append(message); identities.append(peer) } }
    var requests: [UnlockCheckRequest] { lock.withLock { unlockRequests } }
    var messages: [GuardianMessage] { lock.withLock { guardianMessages } }
    var peers: [PeerIdentity] { lock.withLock { identities } }
}

/// Serialises access to the pure state machine for the server's concurrent handlers.
private actor LeaseCoordinator {
    var machine: LeaseStateMachine
    init(_ machine: LeaseStateMachine) { self.machine = machine }
    func handle(_ event: LeaseStateMachine.Event) -> [LeaseStateMachine.Effect] { machine.handle(event) }
    func unlockCheck(_ request: UnlockCheckRequest) -> UnlockDecisionResponse { machine.unlockCheck(request) }
}

private func temporarySocketPath() -> (directory: String, socket: String) {
    let directory = "/private/tmp/mcl-lu-\(UUID().uuidString.prefix(8))"
    return (directory, directory + "/locked-use.sock")
}

/// Runs blocking socket I/O off the cooperative pool so server handlers are never starved.
private func blocking<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(with: Result { try body() }) }
    }
}

private func roundTrip(_ path: String, _ request: UnlockCheckRequest) async throws -> UnlockDecisionResponse {
    try await blocking {
        let fd = try LockedUseSocket.connect(path: path, timeoutMs: 500)
        defer { _ = close(fd) }
        try LockedUseFrameCodec.writeFrame(request, to: fd, timeoutMs: 500)
        return try LockedUseFrameCodec.readMessage(UnlockDecisionResponse.self, from: fd, timeoutMs: 2000)
    }
}

/// Sends raw bytes and reports how the server answered.
private func sendRaw(_ path: String, _ bytes: Data) async throws -> Result<Data, LockedUseFrameError> {
    try await blocking {
        let fd = try LockedUseSocket.connect(path: path, timeoutMs: 500)
        defer { _ = close(fd) }
        _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, MSG_NOSIGNAL) }
        do { return .success(try LockedUseFrameCodec.readFrame(from: fd, timeoutMs: 2000)) } catch let error as LockedUseFrameError {
            return .failure(error)
        }
    }
}

private func makeSocketPair() throws -> (Int32, Int32) {
    var pair: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    try LockedUseFrameCodec.prepareSocket(pair[0])
    try LockedUseFrameCodec.prepareSocket(pair[1])
    return (pair[0], pair[1])
}

private func makeServer(
    _ path: String, verifier: any PeerVerifying = SameUserVerifier(), guardianVerifier: (any PeerVerifying)? = nil,
    handlerTimeoutMs: Int = 2000, recorder: Recorder,
    onUnlock: @escaping @Sendable (UnlockCheckRequest) async -> UnlockDecisionResponse = { .deny(nonce: $0.nonce, reason: "test") },
    onGuardian: @escaping @Sendable (GuardianMessage) async -> GuardianMessage? = { _ in GuardianMessage(kind: .ack) }
) -> UnixLeaseServer {
    UnixLeaseServer(
        configuration: .init(socketPath: path, frameTimeoutMs: 500, guardianIdleTimeoutMs: 1000, handlerTimeoutMs: handlerTimeoutMs),
        pluginVerifier: verifier, guardianVerifier: guardianVerifier ?? verifier,
        onUnlockCheck: { request, peer in recorder.record(request, peer); return await onUnlock(request) },
        onGuardianMessage: { message, peer in recorder.record(message, peer); return await onGuardian(message) }
    )
}

// MARK: - Codec

@Suite struct LockedUseCodecTests {
    @Test func framesAreBigEndianLengthPrefixedJSON() throws {
        let request = UnlockCheckRequest(nonce: testNonce(1))
        let frame = try LockedUseFrameCodec.encode(request)
        let payload = Data(frame.dropFirst(4))
        #expect(Array(frame.prefix(4)) == [0, 0, 0, UInt8(payload.count)])
        let json = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(json["version"] as? Int == 1 && json["kind"] as? String == "unlock_check" && json["nonce"] as? String == testNonce(1))
        #expect(try LockedUseFrameCodec.decode(UnlockCheckRequest.self, from: frame) == request)
        #expect(try LockedUseFrameCodec.decode(frame) == payload)

        let decision = UnlockDecisionResponse(allow: true, nonce: testNonce(2), leaseID: "l", expiresAtEpochMs: 5, reason: nil)
        #expect(try LockedUseFrameCodec.decode(UnlockDecisionResponse.self, from: LockedUseFrameCodec.encode(decision)) == decision)
        let decisionJSON = try #require(JSONSerialization.jsonObject(with: LockedUseFrameCodec.decode(LockedUseFrameCodec.encode(decision))) as? [String: Any])
        #expect(decisionJSON["kind"] as? String == "unlock_decision" && decisionJSON["reason"] == nil)
        for kind in GuardianMessage.Kind.allCases {
            let message = GuardianMessage(kind: kind, leaseID: "l", displayCount: 2, reason: "r", epoch: 9)
            #expect(try LockedUseFrameCodec.decode(GuardianMessage.self, from: LockedUseFrameCodec.encode(message)) == message)
        }
        #expect(LockedUseWire.isValidNonce(LockedUseWire.makeNonce()))
        #expect(LockedUseWire.makeNonce() != LockedUseWire.makeNonce())
    }

    @Test func enforcesBoundsAndStrictMessages() throws {
        #expect(throws: LockedUseFrameError.emptyFrame) { try LockedUseFrameCodec.frame(payload: Data()) }
        #expect(throws: LockedUseFrameError.frameTooLarge(8193)) { try LockedUseFrameCodec.frame(payload: Data(count: 8193)) }
        #expect(try LockedUseFrameCodec.frame(payload: Data(count: 8192)).count == 8196)
        #expect(throws: LockedUseFrameError.truncated) { try LockedUseFrameCodec.decode(Data([0, 0, 0, 5, 1])) }
        #expect(throws: LockedUseFrameError.frameTooLarge(0x0100_0000)) { try LockedUseFrameCodec.decode(Data([1, 0, 0, 0])) }
        #expect(throws: LockedUseFrameError.emptyFrame) { try LockedUseFrameCodec.decode(Data([0, 0, 0, 0])) }

        func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
            try LockedUseFrameCodec.decode(type, from: LockedUseFrameCodec.frame(payload: Data(json.utf8)))
        }
        let nonce = testNonce(3)
        #expect(throws: LockedUseProtocolError.unsupportedVersion) {
            try decode(UnlockCheckRequest.self, #"{"version":2,"kind":"unlock_check","nonce":"\#(nonce)"}"#)
        }
        #expect(throws: LockedUseProtocolError.unexpectedKind) {
            try decode(UnlockCheckRequest.self, #"{"version":1,"kind":"unlock_decision","nonce":"\#(nonce)"}"#)
        }
        #expect(throws: LockedUseProtocolError.invalidField) {
            try decode(UnlockCheckRequest.self, #"{"version":1,"kind":"unlock_check","nonce":"XYZ"}"#)
        }
        #expect(throws: LockedUseProtocolError.unexpectedKind) { try decode(GuardianMessage.self, #"{"version":1,"kind":"unlock"}"#) }
        #expect(throws: LockedUseProtocolError.invalidField) {
            try decode(GuardianMessage.self, #"{"version":1,"kind":"guardian_ready","displayCount":-1}"#)
        }
        #expect(throws: (any Error).self) { try decode(UnlockDecisionResponse.self, #"{"version":1,"kind":"unlock_decision","allow":1,"nonce":"x"}"#) }
        #expect(try decode(GuardianMessage.self, #"{"version":1,"kind":"heartbeat"}"#).typedKind == .heartbeat)
    }

    @Test func fdHelpersAreBoundedAndSignalSafe() throws {
        let (left, right) = try makeSocketPair()
        defer { _ = close(left) }
        let message = GuardianMessage(kind: .heartbeat, epoch: 4)
        try LockedUseFrameCodec.writeFrame(message, to: left, timeoutMs: 100)
        #expect(try LockedUseFrameCodec.readMessage(GuardianMessage.self, from: right, timeoutMs: 100) == message)

        let start = ContinuousClock.now
        #expect(throws: LockedUseFrameError.timedOut) { try LockedUseFrameCodec.readFrame(from: right, timeoutMs: 60) }
        #expect(ContinuousClock.now - start < .milliseconds(500))

        let oversized: [UInt8] = [0, 0, 0x20, 0x01]
        _ = oversized.withUnsafeBytes { send(left, $0.baseAddress, 4, 0) }
        #expect(throws: LockedUseFrameError.frameTooLarge(8193)) { try LockedUseFrameCodec.readFrame(from: right, timeoutMs: 100) }

        _ = [UInt8]([0, 0, 0, 9, 1]).withUnsafeBytes { send(left, $0.baseAddress, 5, 0) }
        _ = close(right)
        #expect(throws: LockedUseFrameError.closed) { try LockedUseFrameCodec.writeFrame(message, to: left, timeoutMs: 100) }
        #expect(throws: LockedUseFrameError.closed) { try LockedUseFrameCodec.readFrame(from: left, timeoutMs: 100) }

        let (a, b) = try makeSocketPair()
        defer { _ = close(a) }
        _ = [UInt8]([0, 0, 0, 9, 1]).withUnsafeBytes { send(b, $0.baseAddress, 5, 0) }
        _ = close(b)
        #expect(throws: LockedUseFrameError.truncated) { try LockedUseFrameCodec.readFrame(from: a, timeoutMs: 100) }
        #expect(throws: LockedUseFrameError.io(ENAMETOOLONG)) {
            try LockedUseSocket.connect(path: "/" + String(repeating: "a", count: 120), timeoutMs: 10)
        }
    }
}

// MARK: - Server

@Suite(.serialized) struct UnixLeaseHandshakeTests {
    @Test func grantsSingleUseLeaseThroughStateMachine() async throws {
        let (directory, path) = temporarySocketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let clock = ManualClock()
        let coordinator = LeaseCoordinator(LeaseStateMachine(configuration: .init(installed: true, enabled: true), now: { clock.now }))
        let recorder = Recorder()
        let server = makeServer(path, recorder: recorder, onUnlock: { await coordinator.unlockCheck($0) }, onGuardian: { message in
            guard message.typedKind == .guardianReady, let lease = message.leaseID else { return GuardianMessage(kind: .ack) }
            let effects = await coordinator.handle(.guardianReady(leaseID: lease, displayCount: message.displayCount ?? 0, now: clock.now))
            return GuardianMessage(kind: effects == [.wakeDisplay] ? .ack : .relock, leaseID: lease)
        })
        try server.start()
        defer { server.stop() }
        var info = stat()
        #expect(lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_mode & 0o777 == 0o600)

        // No lease yet: deny.
        let early = try await roundTrip(path, UnlockCheckRequest(nonce: testNonce(1)))
        #expect(early == .deny(nonce: testNonce(1), reason: "no armed lease"))

        #expect(await coordinator.handle(.beginArm(leaseID: "L1", ttlSeconds: 30, now: clock.now)) == [.armGuardian(leaseID: "L1")])
        let ack = try await blocking { () throws -> GuardianMessage? in
            let fd = try LockedUseSocket.connect(path: path, timeoutMs: 500)
            defer { _ = close(fd) }
            try LockedUseFrameCodec.writeFrame(GuardianMessage(kind: .guardianReady, leaseID: "L1", displayCount: 2), to: fd, timeoutMs: 500)
            return try LockedUseFrameCodec.readMessage(GuardianMessage.self, from: fd, timeoutMs: 2000)
        }
        #expect(ack == GuardianMessage(kind: .ack, leaseID: "L1"))

        let granted = try await roundTrip(path, UnlockCheckRequest(nonce: testNonce(2)))
        #expect(granted.allow && granted.nonce == testNonce(2) && granted.leaseID == "L1" && granted.expiresAtEpochMs != nil)
        let second = try await roundTrip(path, UnlockCheckRequest(nonce: testNonce(3)))
        #expect(second == .deny(nonce: testNonce(3), reason: "lease already consumed"))
        let replay = try await roundTrip(path, UnlockCheckRequest(nonce: testNonce(2)))
        #expect(replay == .deny(nonce: testNonce(2), reason: "nonce replayed"))
        #expect(recorder.requests.map(\.nonce) == [testNonce(1), testNonce(2), testNonce(3), testNonce(2)])
        let peer = try #require(recorder.peers.first)
        #expect(peer.uid == geteuid() && peer.pid == getpid() && peer.roles == [.plugin, .guardian])
    }

    @Test func failsClosedOnUnverifiedPeerAndMalformedFrames() async throws {
        let (directory, path) = temporarySocketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let recorder = Recorder()
        let rejecting = makeServer(path, verifier: RejectingVerifier(), recorder: recorder, onUnlock: {
            UnlockDecisionResponse(allow: true, nonce: $0.nonce)
        })
        try rejecting.start()
        await #expect(throws: LockedUseFrameError.closed) { try await roundTrip(path, UnlockCheckRequest(nonce: testNonce(1))) }
        rejecting.stop()
        #expect(recorder.requests.isEmpty)

        let server = makeServer(path, recorder: recorder, onUnlock: { UnlockDecisionResponse(allow: true, nonce: $0.nonce) })
        try server.start()
        defer { server.stop() }
        let nonce = testNonce(9)
        let malformed: [Data] = [
            try LockedUseFrameCodec.frame(payload: Data("{not json".utf8)),
            try LockedUseFrameCodec.frame(payload: Data(#"{"version":2,"kind":"unlock_check","nonce":"\#(nonce)"}"#.utf8)),
            try LockedUseFrameCodec.frame(payload: Data(#"{"version":1,"kind":"unlock_check","nonce":"short"}"#.utf8)),
            try LockedUseFrameCodec.frame(payload: Data(#"{"version":1,"kind":"mystery"}"#.utf8)),
            Data([0, 0, 0x20, 0x01]) + Data(count: 8193),
            Data([0, 0, 0, 0]),
            Data([0, 0, 0, 40, 0x7b]),  // truncated: peer never finishes the frame
        ]
        for bytes in malformed {
            #expect(try await sendRaw(path, bytes) == .failure(.closed))
        }
        #expect(recorder.requests.isEmpty && recorder.messages.isEmpty)
        // A well-formed request still works afterwards.
        #expect(try await roundTrip(path, UnlockCheckRequest(nonce: nonce)).allow)
    }

    @Test func enforcesRolesSanitisesRepliesAndBoundsHandlers() async throws {
        let (directory, path) = temporarySocketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let recorder = Recorder()
        // Peer verifies as plug-in only: guardian messages are refused.
        let pluginOnly = makeServer(path, guardianVerifier: RejectingVerifier(), recorder: recorder, onUnlock: {
            UnlockDecisionResponse(allow: true, nonce: String($0.nonce.reversed()))  // buggy handler
        })
        try pluginOnly.start()
        let sanitised = try await roundTrip(path, UnlockCheckRequest(nonce: testNonce(5)))
        #expect(sanitised == .deny(nonce: testNonce(5), reason: "nonce mismatch"))
        #expect(try await sendRaw(path, LockedUseFrameCodec.encode(GuardianMessage(kind: .heartbeat))) == .failure(.closed))
        #expect(recorder.messages.isEmpty)
        pluginOnly.stop()

        // Guardian session: multiple frames, nil replies allowed, unlock_check on it is refused.
        let guardian = makeServer(path, recorder: recorder, onGuardian: { message in
            message.typedKind == .heartbeat ? nil : GuardianMessage(kind: .ack, epoch: message.epoch)
        })
        try guardian.start()
        let (replies, unlockOnGuardian) = try await blocking { () throws -> ([GuardianMessage], Result<Data, LockedUseFrameError>) in
            let fd = try LockedUseSocket.connect(path: path, timeoutMs: 500)
            defer { _ = close(fd) }
            var replies: [GuardianMessage] = []
            try LockedUseFrameCodec.writeFrame(GuardianMessage(kind: .guardianReady, leaseID: "g", displayCount: 1, epoch: 1), to: fd, timeoutMs: 500)
            replies.append(try LockedUseFrameCodec.readMessage(GuardianMessage.self, from: fd, timeoutMs: 2000))
            try LockedUseFrameCodec.writeFrame(GuardianMessage(kind: .heartbeat, epoch: 2), to: fd, timeoutMs: 500)
            try LockedUseFrameCodec.writeFrame(GuardianMessage(kind: .hidLatch, reason: "key", epoch: 3), to: fd, timeoutMs: 500)
            replies.append(try LockedUseFrameCodec.readMessage(GuardianMessage.self, from: fd, timeoutMs: 2000))
            try LockedUseFrameCodec.writeFrame(UnlockCheckRequest(nonce: testNonce(6)), to: fd, timeoutMs: 500)
            do { return (replies, .success(try LockedUseFrameCodec.readFrame(from: fd, timeoutMs: 2000))) } catch let error as LockedUseFrameError {
                return (replies, .failure(error))
            }
        }
        #expect(unlockOnGuardian == .failure(.closed))
        #expect(replies == [GuardianMessage(kind: .ack, epoch: 1), GuardianMessage(kind: .ack, epoch: 3)])
        #expect(recorder.messages.map(\.kind) == ["guardian_ready", "heartbeat", "hid_latch"])
        #expect(!recorder.requests.contains { $0.nonce == testNonce(6) })
        guardian.stop()

        // A handler slower than the deadline yields no reply (the plug-in then denies).
        let slow = makeServer(path, handlerTimeoutMs: 50, recorder: recorder, onUnlock: { request in
            try? await Task.sleep(for: .milliseconds(400))
            return UnlockDecisionResponse(allow: true, nonce: request.nonce)
        })
        try slow.start()
        defer { slow.stop() }
        await #expect(throws: LockedUseFrameError.closed) { try await roundTrip(path, UnlockCheckRequest(nonce: testNonce(7))) }
    }

    @Test func lifecycleUnlinksSocketAndGuardsPaths() async throws {
        let (directory, path) = temporarySocketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let recorder = Recorder()
        let server = makeServer(path, recorder: recorder)
        try server.start()
        #expect(server.isRunning)
        #expect(throws: UnixLeaseServer.ServerError.alreadyRunning) { try server.start() }
        var directoryInfo = stat()
        #expect(stat(directory, &directoryInfo) == 0 && directoryInfo.st_mode & 0o777 == 0o700)

        // A second live server on the same path is refused rather than stealing it.
        let competitor = makeServer(path, recorder: recorder)
        #expect(throws: UnixLeaseServer.ServerError.addressInUse) { try competitor.start() }
        #expect(FileManager.default.fileExists(atPath: path))

        // An idle guardian connection is woken and closed by stop().
        let idle = try LockedUseSocket.connect(path: path, timeoutMs: 500)
        defer { _ = close(idle) }
        try LockedUseFrameCodec.writeFrame(GuardianMessage(kind: .heartbeat), to: idle, timeoutMs: 500)
        _ = try await blocking { try LockedUseFrameCodec.readFrame(from: idle, timeoutMs: 2000) }
        let start = ContinuousClock.now
        server.stop()
        #expect(!server.isRunning && !FileManager.default.fileExists(atPath: path))
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(throws: LockedUseFrameError.closed) { try LockedUseFrameCodec.readFrame(from: idle, timeoutMs: 500) }
        server.stop()  // idempotent

        // Stale socket file left by a dead broker is replaced; restart works.
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = try LockedUseSocket.address(for: path)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        try #require(bound == 0)
        _ = close(stale)
        try server.start()
        #expect(try await roundTrip(path, UnlockCheckRequest(nonce: testNonce(1))).allow == false)
        server.stop()

        // A non-socket file at the path is never deleted.
        try Data("keep".utf8).write(to: URL(fileURLWithPath: path))
        #expect(throws: UnixLeaseServer.ServerError.addressInUse) { try server.start() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("keep".utf8))

        let tooLong = "/private/tmp/" + String(repeating: "x", count: 100) + "/locked-use.sock"
        #expect(throws: LockedUseFrameError.io(ENAMETOOLONG)) { try makeServer(tooLong, recorder: recorder).start() }
        #expect(throws: UnixLeaseServer.ServerError.invalidPath) { try makeServer("relative.sock", recorder: recorder).start() }
        #expect(UnixLeaseServer.systemSocketPath == "/Library/Application Support/MacControlLanes/run/locked-use.sock")
    }
}

// MARK: - Display wake

private final class FakePowerAPI: PowerAssertionAPI, @unchecked Sendable {
    private let lock = NSLock()
    var declared: [(String, IOPMUserActiveType, IOPMAssertionID)] = []
    var released: [IOPMAssertionID] = []
    var fail = false
    func declareUserActivity(name: String, type: IOPMUserActiveType, assertionID: inout IOPMAssertionID) -> IOReturn {
        lock.withLock {
            declared.append((name, type, assertionID))
            if fail { return kIOReturnError }
            if assertionID == 0 { assertionID = 77 }
            return kIOReturnSuccess
        }
    }
    func release(_ assertionID: IOPMAssertionID) -> IOReturn { lock.withLock { released.append(assertionID) }; return kIOReturnSuccess }
}

@Suite struct DisplayWakerTests {
    @Test func declaresRemoteActivityAndReleasesOnce() {
        let api = FakePowerAPI()
        do {
            let waker = DisplayWaker(api: api)
            #expect(waker.currentAssertionID == IOPMAssertionID(kIOPMNullAssertionID))
            #expect(waker.wake() && waker.wake())
            #expect(api.declared.map(\.0) == ["Mac Control Lanes locked-use wake", "Mac Control Lanes locked-use wake"])
            #expect(api.declared.map(\.1) == [kIOPMUserActiveRemote, kIOPMUserActiveRemote])
            #expect(api.declared.map(\.2) == [0, 77])  // second call refreshes the same assertion
            waker.release()
            waker.release()
            #expect(api.released == [77] && waker.currentAssertionID == 0)
            #expect(waker.wake())
        }
        #expect(api.released == [77, 77])  // deinit releases the live assertion

        let failing = FakePowerAPI()
        failing.fail = true
        let waker = DisplayWaker(api: failing)
        #expect(!waker.wake() && waker.currentAssertionID == 0)
        waker.release()
        #expect(failing.released.isEmpty)
    }
}
