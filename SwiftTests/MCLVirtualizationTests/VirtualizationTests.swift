import CryptoKit
import Darwin
import Foundation
import MCLContracts
import Testing
@testable import MCLVirtualization

private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcl-vm-test-\(UUID())")
    let store: VMManifestStore
    let id = "studio"
    init(availableBytes: UInt64 = .max) throws { store = try VMManifestStore(root: root) { _ in availableBytes } }
    func create() throws {
        let lock = try store.lock(id)
        defer { lock.release() }
        try store.create(VMManifest(id: id), lock: lock)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@MainActor private final class FakeMachine: VMDriver {
    var machineState: VMMachineState = .stopped
    var guest = VMGuestReadiness(session: .active, desktopVerified: true)
    var events: [String] = []
    var failValidation = false, failRestore = false, failSave = false, failStop = false
    var consoleClose: (@Sendable () -> Void)?
    var beforeResume: (() throws -> Void)?
    func start() throws { events.append("start"); machineState = .running }
    func pauseInRAM() throws { events.append("pause"); machineState = .paused }
    func resumeFromRAM() throws { try beforeResume?(); events.append("resume"); machineState = .running }
    func validateSaveRestore() throws { events.append("validate"); if failValidation { throw failure } }
    func savePaused(to url: URL) throws {
        #expect(machineState == .paused); events.append("save")
        try Data("test machine memory".utf8).write(to: url)
        if failSave { throw failure }
    }
    func stopAfterSave() throws { events.append("release"); if failStop { throw failure }; machineState = .stopped }
    func restorePaused(from url: URL) throws {
        #expect(machineState == .stopped); events.append("restore")
        if failRestore { throw failure }; machineState = .paused
    }
    func gracefulShutdown() throws { events.append("requestStop"); machineState = .stopped }
    func probeGuest() throws -> VMGuestReadiness { guest }
    func showConsole(onClose: @escaping @Sendable () -> Void) throws { consoleClose = onClose }
    func closeConsole() { consoleClose?(); consoleClose = nil }
    func connectGuest() throws -> VMGuestConnection { throw failure }
    var failure: MCLError { MCLError(code: .unsupported, message: "fixture failure") }
}

private struct AuthPair: Sendable {
    let host: VMStream, guest: VMStream
    let hostKey = Curve25519.Signing.PrivateKey(), guestKey = Curve25519.Signing.PrivateKey()
    init() throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw posixFailure("socketpair") }
        host = try VMStream(taking: descriptors[0], timeoutSeconds: 2); guest = try VMStream(taking: descriptors[1], timeoutSeconds: 2)
    }
    func handshake(wrongHost: Bool = false, wrongGuest: Bool = false, guestID: String = "studio") async throws -> (VsockAuthChannel, VsockAuthChannel) {
        async let guestSide = backgroundIO {
            try VsockAuthChannel.authenticate(stream: guest, role: .guest, laneID: guestID, identity: guestKey,
                                              pinnedPeer: wrongHost ? Curve25519.Signing.PrivateKey().publicKey : hostKey.publicKey)
        }
        let hostSide = try await backgroundIO {
            try VsockAuthChannel.authenticate(stream: host, role: .host, laneID: "studio", identity: hostKey,
                                              pinnedPeer: wrongGuest ? Curve25519.Signing.PrivateKey().publicKey : guestKey.publicKey)
        }
        return try await (hostSide, guestSide)
    }
}

private final class TestBundleMarker: NSObject {}

private var lanesVMExecutable: URL {
    Bundle(for: TestBundleMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("lanes-vm")
}

@Suite(.serialized) struct MCLVirtualizationTests {
    @Test func manifestCRUDAndSparseAllocation() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store, id = fixture.id, lock = try store.lock(id)
        let defaults = VMManifest(id: id)
        #expect(defaults.cpuCount == 4 && defaults.memoryMiB == 8192 && defaults.diskGiB == 64)
        #expect(defaults.displayWidth == 1440 && defaults.displayHeight == 900 && defaults.vsockPort == 5120)
        try store.create(defaults, lock: lock)
        #expect(try store.load(id) == defaults); #expect(try store.listIDs() == [id])
        let paths = try store.paths(id)
        func mode(_ url: URL) throws -> Int { try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) }
        #expect(try mode(store.root) == 0o700); #expect(try mode(paths.directory) == 0o700)
        #expect(try mode(paths.manifest) == 0o600); #expect(try mode(paths.disk) == 0o600); #expect(try mode(paths.hostKey) == 0o600)
        let empty = try store.diskAllocation(id)
        #expect(empty.logicalBytes == Int64(64) << 30); #expect(empty.allocatedBytes < 1 << 20)
        let disk = try FileHandle(forWritingTo: paths.disk)
        try disk.seek(toOffset: UInt64(32) << 30); try disk.write(contentsOf: Data(repeating: 7, count: 16_384)); try disk.synchronize(); try disk.close()
        let used = try store.diskAllocation(id); #expect(used.logicalBytes == empty.logicalBytes); #expect(used.allocatedBytes > empty.allocatedBytes)
        var edited = defaults; edited.label = "Studio Mac"; edited.iCloudEnrolled = true
        try store.save(edited, lock: lock); #expect(try store.load(id) == edited)
        #expect(throws: (any Error).self) { try store.create(defaults, lock: lock) }
        try store.delete(id, lock: lock); #expect(try store.listIDs().isEmpty)
    }

    @Test func singleWriterIncludesDeleteAndRecreate() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store, id = fixture.id
        do {
            let first = try store.lock(id); try store.create(VMManifest(id: id), lock: first)
            let secondStore = try VMManifestStore(root: fixture.root)
            #expect(throws: (any Error).self) { try secondStore.lock(id) }
            #expect(throws: (any Error).self) { try store.delete(id, lock: store.lock("other")) }
            try store.delete(id, lock: first)
            _ = withExtendedLifetime(first) { #expect(throws: (any Error).self) { try secondStore.lock(id) } }
        }
        try fixture.create(); #expect(try store.load(id).label == id)
    }

    @Test func rejectsTraversalSymlinkAndOversizedDisk() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store
        for id in ["../escape", ".", "a/b", "Ü", "", "hello\n", String(repeating: "a", count: 33)] {
            #expect(throws: (any Error).self) { try store.paths(id) }
        }
        var bad = VMManifest(id: "bad"); bad.diskGiB = Int.max
        #expect(throws: (any Error).self) { try store.create(bad, lock: store.lock("bad")) }
        try FileManager.default.createSymbolicLink(at: try store.paths("alias").directory, withDestinationURL: fixture.root)
        #expect(throws: (any Error).self) { try store.load("alias") }
    }

    @MainActor @Test func readinessIsNotMachineState() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }; try fixture.create()
        let id = fixture.id, machine = FakeMachine(), supervisor = VMSupervisor(store: fixture.store) { _, _ in machine }
        #expect(await supervisor.status(id: id).state == .stopped)
        #expect(try await supervisor.start(id: id).state == .setupRequired)
        try await supervisor.pair(id: id, guestPublicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        #expect(await supervisor.status(id: id).state == .ready)
        machine.guest = .init(session: .locked, desktopVerified: true)
        let locked = await supervisor.status(id: id)
        #expect(locked.guestSessionState == .locked && locked.note == "guest_locked" && locked.state != .ready)
        machine.guest = .init(session: .active, desktopVerified: false)
        #expect(await supervisor.status(id: id).state == .setupRequired)
        #expect(try await supervisor.stop(id: id, mode: "pause").state == .pausedInRAM)
        machine.guest = .init(session: .active, desktopVerified: true)
        #expect(try await supervisor.start(id: id).state == .ready)
        #expect(try await supervisor.stop(id: id, mode: "shutdown").state == .stopped)
        #expect(machine.events == ["start", "pause", "resume", "requestStop"])
    }

    @MainActor @Test func operatorConsoleExcludesAgentLeaseAndSuspend() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }; try fixture.create()
        let id = fixture.id, machine = FakeMachine(), supervisor = VMSupervisor(store: fixture.store) { _, _ in machine }
        _ = try await supervisor.start(id: id); #expect(machine.consoleClose == nil)
        try await supervisor.login(id: id)
        do { _ = try await supervisor.withGuestWriteLease(id: id) { _ in true }; Issue.record("write while console open") }
        catch let error as MCLError { #expect(error.code == .busy) }
        await #expect(throws: MCLError.self) { try await supervisor.suspendToDisk(id: id) }
        machine.consoleClose?()
        for _ in 0..<200 where await supervisor.status(id: id).note == "Operator console owns input" { await Task.yield() }
        #expect(try await supervisor.stop(id: id, mode: "shutdown").state == .stopped)
    }

    @MainActor @Test func durableSuspendThenSingleRestore() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }; try fixture.create()
        let id = fixture.id, store = fixture.store, source = FakeMachine(), target = FakeMachine()
        let first = VMSupervisor(store: store) { _, _ in source }
        _ = try await first.start(id: id)
        #expect(try await first.suspendToDisk(id: id).state == .suspendedToDisk)
        #expect(source.events == ["start", "validate", "pause", "save", "release"])
        let paths = try store.paths(id)
        #expect(try store.load(id).savedStateDigest == VMManifestStore.digest(paths.saved))
        let second = VMSupervisor(store: store) { _, _ in target }
        target.beforeResume = { () throws -> Void in
            let restored = try store.load(id)
            #expect(restored.savedStateDigest == nil); #expect(!FileManager.default.fileExists(atPath: paths.saved.path))
        }
        _ = try await second.restoreFromDisk(id: id)
        do { _ = try await second.restoreFromDisk(id: id); Issue.record("restored twice") }
        catch let error as MCLError { #expect(error.code == .restoreIncompatible) }
        _ = try await second.start(id: id)
        #expect(target.events == ["validate", "restore", "resume"])
    }

    @MainActor @Test func oldWindowCloseCannotReleaseNewConsoleLease() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }; try fixture.create()
        let machine = FakeMachine(), supervisor = VMSupervisor(store: fixture.store) { _, _ in machine }
        _ = try await supervisor.start(id: fixture.id); try await supervisor.login(id: fixture.id)
        let oldClose = try #require(machine.consoleClose)
        machine.machineState = .stopped
        _ = try await supervisor.start(id: fixture.id); #expect(machine.consoleClose == nil)
        try await supervisor.login(id: fixture.id)
        oldClose(); await Task.yield()
        await #expect(throws: MCLError.self) { try await supervisor.suspendToDisk(id: fixture.id) }
        await #expect(throws: MCLError.self) { try await supervisor.prepareForTermination() }
    }

    @MainActor @Test func suspendNeverClobbersUncommittedCheckpoint() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }; try fixture.create()
        let machine = FakeMachine(), supervisor = VMSupervisor(store: fixture.store) { _, _ in machine }
        _ = try await supervisor.start(id: fixture.id)
        let paths = try fixture.store.paths(fixture.id), marker = Data("previous checkpoint".utf8)
        try marker.write(to: paths.saved)
        await #expect(throws: MCLError.self) { try await supervisor.suspendToDisk(id: fixture.id) }
        let temp = paths.directory.appendingPathComponent("new-checkpoint")
        try Data([1, 2, 3]).write(to: temp)
        #expect(throws: (any Error).self) { try VMManifestStore.publishFile(temp, to: paths.saved, replacing: false) }
        #expect(try Data(contentsOf: paths.saved) == marker); #expect(machine.machineState == .running)
    }

    @MainActor @Test(arguments: ["bytes", "config", "disk", "framework"]) func incompatibleRestoreNeverColdBoots(damage: String) async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }; try fixture.create()
        let id = fixture.id, store = fixture.store, machine = FakeMachine(), supervisor = VMSupervisor(store: store) { _, _ in machine }
        _ = try await supervisor.start(id: id); _ = try await supervisor.suspendToDisk(id: id)
        let paths = try store.paths(id)
        switch damage {
        case "bytes": try Data("broken".utf8).write(to: paths.saved)
        case "config": var manifest = try store.load(id); manifest.memoryMiB += 1; try store.save(manifest, lock: store.lock(id))
        case "disk": let disk = try FileHandle(forWritingTo: paths.disk); try disk.write(contentsOf: Data([1])); try disk.close()
        default: machine.failRestore = true
        }
        do { _ = try await supervisor.start(id: id); Issue.record("incompatible restore accepted") }
        catch let error as MCLError { #expect(error.code == .restoreIncompatible) }
        #expect(try store.load(id).state == .suspendedToDisk); #expect(machine.events.filter { $0 == "start" }.count == 1)
        #expect(!machine.events.contains("resume"))
    }

    @MainActor @Test func failedSuspendIsRecoverable() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }; try fixture.create()
        let id = fixture.id, machine = FakeMachine(), store = fixture.store, supervisor = VMSupervisor(store: store) { _, _ in machine }
        _ = try await supervisor.start(id: id)
        machine.failValidation = true
        await #expect(throws: MCLError.self) { try await supervisor.suspendToDisk(id: id) }; #expect(machine.machineState == .running)
        machine.failValidation = false; machine.failSave = true
        await #expect(throws: MCLError.self) { try await supervisor.suspendToDisk(id: id) }
        #expect(machine.machineState == .paused); #expect(try store.load(id).savedStateDigest == nil)
        #expect(try !FileManager.default.contentsOfDirectory(atPath: store.paths(id).directory.path).contains(where: { $0.hasPrefix(".save-") }))
        machine.failSave = false; machine.failStop = true
        await #expect(throws: MCLError.self) { try await supervisor.suspendToDisk(id: id) }
        await #expect(throws: MCLError.self) { try await supervisor.start(id: id) }
        machine.failStop = false; #expect(try await supervisor.suspendToDisk(id: id).state == .suspendedToDisk)
    }

    @Test func authenticatedSocketpairRoundTrip() async throws { try await VMChannelSelfTest.run() }

    @Test func simultaneousFullDuplexUsesDisjointNonces() async throws {
        let pair = try AuthPair(), (host, guest) = try await pair.handshake()
        let payload = String(repeating: "x", count: 4096)
        @Sendable func lines(_ prefix: String) -> [Data] {
            (0..<64).map { Data("{\"jsonrpc\":\"2.0\",\"id\":\"\(prefix)-\($0)\",\"method\":\"\(payload)\"}\n".utf8) }
        }
        var nonces = Set<Data>()
        for counter in Array(UInt64(0)...64) + [UInt64.max - 1] {
            for role in [VsockPeerRole.host, .guest] {
                let nonce = try role.nonce(sequence: counter)
                #expect(nonces.insert(nonce.withUnsafeBytes { Data($0) }).inserted)
            }
        }
        let requests = lines("host"), responses = lines("guest")
        async let sendHost: Void = backgroundIO { for line in requests { try host.sendLine(line) } }
        async let sendGuest: Void = backgroundIO { for line in responses { try guest.sendLine(line) } }
        async let readHost = backgroundIO { try responses.map { _ in try host.receiveLine() } }
        async let readGuest = backgroundIO { try requests.map { _ in try guest.receiveLine() } }
        let (_, _, toHost, toGuest) = try await (sendHost, sendGuest, readHost, readGuest)
        #expect(toHost == responses); #expect(toGuest == requests)
    }

    @Test func encryptedFrameArrivesOneByteAtATime() async throws {
        let pair = try AuthPair(), (host, guest) = try await pair.handshake()
        let line = Data("{\"jsonrpc\":\"2.0\",\"method\":\"fragmented\"}\n".utf8)
        try host.sendLine(line)
        let ciphertext = try pair.guest.readPacket(limit: 256)
        let packet = withUnsafeBytes(of: UInt32(ciphertext.count).bigEndian) { Data($0) } + ciphertext
        async let received = backgroundIO { try guest.receiveLine() }
        try await backgroundIO {
            for var byte in packet {
                guard Darwin.write(pair.host.descriptor, &byte, 1) == 1 else { throw posixFailure("write test fragment") }
                usleep(1000)
            }
        }
        let delivered = try await received
        #expect(delivered == line)
    }

    @Test func ciphertextUnderAnotherSessionKeyIsRejected() async throws {
        let original = try AuthPair(), other = try AuthPair()
        let (host, _) = try await original.handshake(), (_, guest) = try await other.handshake()
        try host.sendLine(Data("{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}\n".utf8))
        try other.host.writePacket(original.guest.readPacket(limit: 256), limit: 256)
        #expect(throws: CryptoKitError.self) { try guest.receiveLine() }
        #expect(throws: (any Error).self) { try guest.receiveLine() }
    }

    @Test func nonceCounterCannotWrapOrContinueAfterFailure() throws {
        let key = SymmetricKey(size: .bits256)
        let expiring = VsockAuthChannel.Direction(key, sender: .host, sequence: .max - 1)
        _ = try expiring.next { _, counter in counter }
        #expect(throws: MCLError.self) { try expiring.next { _, _ in Issue.record("nonce wrapped") } }
        let broken = VsockAuthChannel.Direction(key, sender: .guest)
        #expect(throws: CryptoKitError.self) { try broken.next { _, _ in throw CryptoKitError.authenticationFailure } }
        #expect(throws: MCLError.self) { try broken.next { _, _ in Issue.record("reused failed direction") } }
    }

    @Test func oversizedCiphertextHeaderIsRejectedBeforeReadingPayload() async throws {
        let pair = try AuthPair(), (_, guest) = try await pair.handshake()
        var length = UInt32.max.bigEndian
        #expect(Darwin.write(pair.host.descriptor, &length, 4) == 4)
        #expect(throws: MCLError.self) { try guest.receiveLine() }
    }

    @Test func vmDescriptorReleasedOnlyAfterStreamDeinit() throws {
        let descriptorsReleased = DispatchSemaphore(value: 0)
        let pair = try AuthPair()
        var stream: VMStream? = try VMStream(taking: dup(pair.host.descriptor), onRelease: { descriptorsReleased.signal() })
        var retained = stream
        stream = nil
        #expect(descriptorsReleased.wait(timeout: .now()) == .timedOut)
        try retained?.writePacket(Data([42]), limit: 1)
        #expect(try pair.guest.readPacket(limit: 1) == Data([42]))
        retained = nil
        #expect(descriptorsReleased.wait(timeout: .now() + 1) == .success)
    }

    @MainActor @Test func saveSpacePreflightRefusesBeforePauseOrFileCreation() async throws {
        let required = UInt64(8192 + 512) << 20
        let fixture = try Fixture(availableBytes: required - 1); defer { fixture.cleanup() }; try fixture.create()
        let machine = FakeMachine(), supervisor = VMSupervisor(store: fixture.store) { _, _ in machine }
        _ = try await supervisor.start(id: fixture.id)
        do { _ = try await supervisor.suspendToDisk(id: fixture.id); Issue.record("low-space suspend accepted") }
        catch let error as NSError { #expect(error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC)) }
        #expect(machine.machineState == .running && machine.events == ["start", "validate"])
        let paths = try fixture.store.paths(fixture.id)
        #expect(try fixture.store.load(fixture.id).savedStateDigest == nil)
        #expect(try !FileManager.default.contentsOfDirectory(atPath: paths.directory.path).contains { $0.hasSuffix(".vzvmsave") })
        let exact = try VMManifestStore(root: fixture.root) { directory in #expect(directory == paths.directory); return required }
        try exact.preflightSave(fixture.store.load(fixture.id), in: paths.directory)
        #expect(try VMManifestStore.freeBytes(at: paths.directory) > 0)
    }

    @MainActor @Test func terminationKeepsUnsavedVMResidentAndRetryable() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }; try fixture.create()
        let machine = FakeMachine(), supervisor = VMSupervisor(store: fixture.store) { _, _ in machine }
        _ = try await supervisor.start(id: fixture.id)
        machine.failSave = true
        await #expect(throws: MCLError.self) { try await supervisor.prepareForTermination() }
        #expect(await supervisor.status(id: fixture.id).state == .pausedInRAM)
        machine.failSave = false
        try await supervisor.prepareForTermination()
        #expect(try fixture.store.load(fixture.id).state == .suspendedToDisk && machine.machineState == .stopped)
        await #expect(throws: MCLError.self) { try await supervisor.start(id: fixture.id) }
    }

    @Test func controlSocketRecoversStaleButPreservesLiveAndForeignPaths() throws {
        let root = URL(fileURLWithPath: "/tmp/mcl-ctl-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try VMManifestStore(root: root), endpoint = root.appendingPathComponent(".control.sock")
        let parked = root.appendingPathComponent("parked.sock")
        var first: VMControlListener? = try VMControlListener(store: store)
        #expect(first != nil); #expect(throws: MCLError.self) { try VMControlListener(store: store) }
        try FileManager.default.moveItem(at: endpoint, to: parked)
        first?.close(); first = nil
        try FileManager.default.moveItem(at: parked, to: endpoint)
        #expect(throws: (any Error).self) { try VMControlListener.connect(root: root) }
        var current: VMControlListener? = try VMControlListener(store: store)
        #expect(current != nil); _ = try VMControlListener.connect(root: root)
        let otherStore = try VMManifestStore(root: root.appendingPathComponent("other"))
        let other = try VMControlListener(store: otherStore)
        try FileManager.default.removeItem(at: endpoint)
        try FileManager.default.moveItem(at: otherStore.root.appendingPathComponent(".control.sock"), to: endpoint)
        current?.close(); current = nil
        try withExtendedLifetime(other) {
            #expect(throws: MCLError.self) { try VMControlListener(store: store) }
            _ = try VMControlListener.connect(root: root)
        }
        try FileManager.default.removeItem(at: endpoint)
        let sentinel = Data([1, 2, 3]); try sentinel.write(to: endpoint)
        #expect(throws: MCLError.self) { try VMControlListener(store: store) }
        #expect(try Data(contentsOf: endpoint) == sentinel)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: lanesVMExecutable.path)), arguments: [SIGINT, SIGTERM])
    func emptyDaemonHandlesSignalAsSoonAsSocketAppears(number: Int32) async throws {
        let root = URL(fileURLWithPath: "/tmp/mcl-signal-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = root.appendingPathComponent(".control.sock"), process = Process()
        process.executableURL = lanesVMExecutable; process.arguments = ["daemon"]
        process.environment = ProcessInfo.processInfo.environment.merging(["MCL_VM_ROOT": root.path]) { _, new in new }
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() } }
        let startDeadline = ContinuousClock.now + .seconds(8)
        while process.isRunning && !FileManager.default.fileExists(atPath: endpoint.path) && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(process.isRunning && FileManager.default.fileExists(atPath: endpoint.path))
        try #require(kill(process.processIdentifier, number) == 0)
        let stopDeadline = ContinuousClock.now + .seconds(8)
        while process.isRunning && ContinuousClock.now < stopDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        #expect(process.terminationReason == .exit && process.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: endpoint.path))
    }

    @Test(arguments: ["ready", "locked", "denied", "host"]) func probeRequiresGuestRoleAndDesktopPermissions(scenario: String) async throws {
        let pair = try AuthPair(), (host, guest) = try await pair.handshake()
        let state = scenario == "locked" ? "locked" : "active"
        async let server: Void = backgroundIO {
            func request(_ expected: String) throws {
                let frame = try JSONDecoder().decode(JSONValue.self, from: guest.receiveLine())
                #expect(frame["method"] == .string(expected))
            }
            try request("initialize")
            let first: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .int(1), "result": .object(["protocolVersion": .string(MCLConstants.mcpProtocolVersion)])])
            try guest.sendLine(JSONEncoder().encode(first) + Data([10]))
            try request("notifications/initialized"); try request("tools/call")
            let report: JSONValue = .object(["sessionState": .string(state), "permissions": .object([
                "accessibility": .string("granted"), "screenRecording": .string(scenario == "denied" ? "denied" : "granted")])])
            let role = scenario == "host" ? "host" : "guest"
            let result: JSONValue = .object(["structuredContent": report, "content": .array([.object(["type": .string("text"), "text": .string("\(role) · \(state)")])])])
            try guest.sendLine(JSONEncoder().encode(JSONValue.object(["jsonrpc": .string("2.0"), "id": .int(2), "result": result])) + Data([10]))
        }
        if scenario == "host" { #expect(throws: MCLError.self) { try VMGuestProtocol.probe(host) } }
        else {
            let readiness = try VMGuestProtocol.probe(host)
            #expect(readiness.desktopVerified == (scenario == "ready")); #expect(readiness.session.rawValue == state)
        }
        try await server
    }

    @Test(arguments: ["host", "guest", "lane"]) func rejectedHandshake(which: String) async throws {
        let pair = try AuthPair()
        await #expect(throws: (any Error).self) { try await pair.handshake(wrongHost: which == "host", wrongGuest: which == "guest", guestID: which == "lane" ? "another" : "studio") }
    }

    @Test(arguments: [true, false]) func ciphertextIsOpaqueAndSequenced(tamper: Bool) async throws {
        let pair = try AuthPair(); let (host, guest) = try await pair.handshake()
        let line = Data("{\"jsonrpc\":\"2.0\",\"id\":12345,\"method\":\"private-window-name\"}\n".utf8)
        #expect(throws: (any Error).self) { try host.sendLine(line + line) }
        try host.sendLine(line)
        var wire = try pair.guest.readPacket(limit: 1024); #expect(wire.range(of: Data("private-window-name".utf8)) == nil)
        if tamper { wire[0] ^= 1 } else {
            try pair.host.writePacket(wire, limit: 1024); #expect(try guest.receiveLine() == line)
        }
        try pair.host.writePacket(wire, limit: 1024)
        #expect(throws: (any Error).self) { try guest.receiveLine() }
    }

    @Test func guestEnrollmentIsPinnedAndIdempotent() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let host = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let export = try VMGuestEnrollment.enroll(id: fixture.id, hostPublicKey: host, root: fixture.root)
        let initial = try Data(contentsOf: export)
        _ = try VMGuestEnrollment.enroll(id: fixture.id, hostPublicKey: host, root: fixture.root)
        let enrollment = try VMGuestEnrollment.load(root: fixture.root)
        #expect(enrollment.identity.publicKey.rawRepresentation == initial); #expect(enrollment.pinnedHost.rawRepresentation == host)
        #expect(throws: MCLError.self) { try VMGuestEnrollment.enroll(id: "other", hostPublicKey: host, root: fixture.root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.root.appendingPathComponent("enrollment.json").path)
        #expect(throws: MCLError.self) { try VMGuestEnrollment.load(root: fixture.root) }
    }
}
