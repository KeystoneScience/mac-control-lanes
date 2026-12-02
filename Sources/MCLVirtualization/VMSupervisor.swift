import CryptoKit
import Darwin
import Foundation
import MCLContracts

public struct VMGuestReadiness: Codable, Sendable, Equatable {
    public let session: GUISessionState
    public let desktopVerified: Bool

    public init(session: GUISessionState, desktopVerified: Bool) {
        self.session = session
        self.desktopVerified = desktopVerified
    }
}

enum VMMachineState { case stopped, running, paused, other }

@MainActor protocol VMDriver: AnyObject, Sendable {
    var machineState: VMMachineState { get }
    func start() async throws
    func pauseInRAM() async throws
    func resumeFromRAM() async throws
    func validateSaveRestore() throws
    func savePaused(to url: URL) async throws
    func stopAfterSave() async throws
    func restorePaused(from url: URL) async throws
    func gracefulShutdown() async throws
    func probeGuest() async throws -> VMGuestReadiness
    func showConsole(onClose: @escaping @Sendable () -> Void) throws
    func closeConsole()
    func connectGuest() async throws -> VMGuestConnection
}

public final class VMGuestConnection: Sendable {
    public let channel: VsockAuthChannel
    init(_ channel: VsockAuthChannel) { self.channel = channel }
    deinit { channel.close() }
}

public actor VMSupervisor: VMSupervisorProtocol {
    typealias Factory = @MainActor @Sendable (VMManifest, VMPaths) throws -> any VMDriver
    private struct Instance {
        let driver: any VMDriver
        let lock: VMFileLock
    }
    public nonisolated let store: VMManifestStore
    private let factory: Factory
    private var live: [String: Instance] = [:]
    private var busy = Set<String>()
    private var consoles: [String: UUID] = [:]
    private var terminating = false

    public init(store: VMManifestStore) {
        self.store = store
        factory = { manifest, paths in
            #if arch(arm64)
            return try VZMacRunner(manifest: manifest, paths: paths)
            #else
            throw MCLError(code: .unsupported, message: "macOS VMs require Apple silicon")
            #endif
        }
    }

    init(store: VMManifestStore, factory: @escaping Factory) { self.store = store; self.factory = factory }

    private func enter(_ id: String) throws {
        try VMManifestStore.validateID(id)
        guard !terminating else { throw MCLError(code: .busy, message: "VM supervisor is shutting down", retryable: true) }
        guard busy.insert(id).inserted else { throw MCLError(code: .busy, message: "VM has an operation in progress", retryable: true) }
    }

    private func rejectConsole(_ id: String) throws {
        guard consoles[id] == nil else { throw MCLError(code: .busy, message: "Operator console owns input") }
    }

    public func listVMs() async -> [VMStatusSnapshot] {
        (try? await listChecked()) ?? []
    }

    public func listChecked() async throws -> [VMStatusSnapshot] {
        var statuses: [VMStatusSnapshot] = []
        for id in try store.listIDs() { statuses.append(await status(id: id)) }
        return statuses
    }

    public func status(id: String) async -> VMStatusSnapshot {
        do {
            if busy.contains(id) {
                guard let instance = live[id] else { return .init(id: id, state: .starting, note: "Operation in progress") }
                let state: VMLifecycleState = switch await instance.driver.machineState {
                case .paused: .pausedInRAM
                case .stopped: .stopped
                case .running, .other: .degraded
                }
                return .init(id: id, state: state, note: "Operation in progress; guest readiness not probed")
            }
            try enter(id); defer { busy.remove(id) }
            if let instance = live[id] { return try await snapshot(store.load(id), instance) }
            let lock = try store.lock(id)
            return try withExtendedLifetime(lock) {
                let manifest = try store.load(id)
                if manifest.state == .suspendedToDisk { return .init(id: id, state: .suspendedToDisk) }
                return .init(id: id, state: .stopped)
            }
        } catch {
            let failure = error as NSError
            return .init(id: id, state: failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT) ? .notConfigured : .unavailable,
                         note: (error as? MCLError)?.message ?? error.localizedDescription)
        }
    }

    private func snapshot(_ manifest: VMManifest, _ instance: Instance) async throws -> VMStatusSnapshot {
        let id = manifest.id
        switch await instance.driver.machineState {
        case .stopped:
            await retireStopped(id, instance)
            return .init(id: id, state: manifest.state == .suspendedToDisk ? .suspendedToDisk : .stopped)
        case .paused: return .init(id: id, state: .pausedInRAM)
        case .other: return .init(id: id, state: .degraded, note: "Machine is transitioning or unavailable")
        case .running:
            guard consoles[id] == nil else { return .init(id: id, state: .setupRequired, note: "Operator console owns input") }
            guard manifest.pairedGuestPublicKeyBase64 != nil else { return .init(id: id, state: .setupRequired, note: "Guest not paired") }
            do {
                let readiness = try await instance.driver.probeGuest()
                let ready = readiness.session == .active && readiness.desktopVerified
                return .init(id: id, state: ready ? .ready : (readiness.session == .locked ? .degraded : .setupRequired),
                             guestSessionState: readiness.session, transport: "authenticated_vsock",
                             note: ready ? nil : (readiness.session == .locked ? "guest_locked" : "Guest desktop not verified"))
            } catch { return .init(id: id, state: .setupRequired, guestSessionState: .unknown, note: "Guest handshake/readiness unavailable") }
        }
    }

    private func retireStopped(_ id: String, _ instance: Instance) async {
        if consoles.removeValue(forKey: id) != nil { await instance.driver.closeConsole() }
        live[id] = nil
        instance.lock.release()
    }

    public func start(id: String) async throws -> VMStatusSnapshot {
        try await start(id: id, requireSaved: false)
    }

    public func restoreFromDisk(id: String) async throws -> VMStatusSnapshot {
        try await start(id: id, requireSaved: true)
    }

    public func suspendToDisk(id: String) async throws -> VMStatusSnapshot {
        try await stop(id: id, mode: "suspend")
    }

    private func start(id: String, requireSaved: Bool) async throws -> VMStatusSnapshot {
        try enter(id); defer { busy.remove(id) }
        var lock = try live[id]?.lock ?? store.lock(id)
        defer { if live[id] == nil { lock.release() } }
        var manifest = try store.load(id)
        let paths = try store.paths(id)
        if let existing = live[id], await existing.driver.machineState == .stopped {
            await retireStopped(id, existing)
            lock = try store.lock(id)
        }
        try rejectConsole(id)
        let restoring = manifest.state == .suspendedToDisk || manifest.savedStateDigest != nil
        if requireSaved && !restoring { throw MCLError(code: .restoreIncompatible, message: "No unconsumed saved state") }
        if restoring {
            guard live[id] == nil else { throw MCLError(code: .busy, message: "Saved guest still resident; finish suspend first") }
            guard manifest.state == .suspendedToDisk, let digest = manifest.savedStateDigest,
                  (try? await backgroundIO { try VMManifestStore.digest(paths.saved) }) == digest,
                  let config = manifest.savedConfigurationDigest, (try? await backgroundIO { [manifest] in try Self.configDigest(manifest, paths) }) == config else {
                throw MCLError(code: .restoreIncompatible, message: "Saved machine state, backing disk or configuration changed")
            }
        }
        let instance: Instance
        do {
            if let current = live[id] { instance = current }
            else { instance = Instance(driver: try await factory(manifest, paths), lock: lock) }
            if restoring {
                try await instance.driver.validateSaveRestore()
                try await instance.driver.restorePaused(from: paths.saved)
            }
        } catch {
            if restoring { throw MCLError(code: .restoreIncompatible, message: "Unable to restore the saved machine on this host/configuration") }
            throw error
        }
        if restoring {
            manifest.savedStateDigest = nil; manifest.savedConfigurationDigest = nil; manifest.state = .pausedInRAM
            try store.save(manifest, lock: lock)
            live[id] = instance
            try FileManager.default.removeItem(at: paths.saved)
            try await instance.driver.resumeFromRAM()
        } else {
            guard !FileManager.default.fileExists(atPath: paths.saved.path) else {
                throw MCLError(code: .restoreIncompatible, message: "Uncommitted saved state; operator recovery required")
            }
            switch await instance.driver.machineState {
            case .paused: try await instance.driver.resumeFromRAM()
            case .stopped: try await instance.driver.start()
            case .running: break
            case .other: throw MCLError(code: .busy, message: "VM is transitioning")
            }
        }
        live[id] = instance
        manifest.state = .setupRequired
        try store.save(manifest, lock: lock)
        return try await snapshot(manifest, instance)
    }

    public func stop(id: String, mode: String) async throws -> VMStatusSnapshot {
        try enter(id); defer { busy.remove(id) }
        return try await stopResident(id: id, mode: mode)
    }

    public func prepareForTermination() async throws {
        guard !terminating, busy.isEmpty else {
            throw MCLError(code: .busy, message: "Finish the VM operation before terminating the supervisor")
        }
        terminating = true
        do {
            for (id, instance) in Array(live) where await instance.driver.machineState == .stopped {
                await retireStopped(id, instance)
            }
            guard consoles.isEmpty else { throw MCLError(code: .busy, message: "Close the operator console before terminating the supervisor") }
            for id in live.keys.sorted() { _ = try await stopResident(id: id, mode: "suspend") }
        } catch { terminating = false; throw error }
    }

    private func stopResident(id: String, mode: String) async throws -> VMStatusSnapshot {
        try rejectConsole(id)
        guard ["suspend", "pause", "shutdown"].contains(mode) else { throw MCLError(code: .invalidRequest, message: "Unknown stop mode") }
        guard let instance = live[id] else { throw MCLError(code: .guestAsleep, message: "VM is not resident") }
        var manifest = try store.load(id)
        let paths = try store.paths(id)
        if manifest.savedStateDigest != nil && mode != "suspend" { throw MCLError(code: .busy, message: "Finish pending suspend first") }
        switch mode {
        case "pause":
            if await instance.driver.machineState != .paused { try await instance.driver.pauseInRAM() }
            manifest.state = .pausedInRAM
        case "suspend":
            if manifest.savedStateDigest == nil {
                guard !FileManager.default.fileExists(atPath: paths.saved.path) else {
                    throw MCLError(code: .restoreIncompatible, message: "Uncommitted saved state; operator recovery required")
                }
                try await instance.driver.validateSaveRestore()
                try store.preflightSave(manifest, in: paths.directory)
                if await instance.driver.machineState != .paused { try await instance.driver.pauseInRAM() }
                manifest.state = .pausedInRAM
                try store.save(manifest, lock: instance.lock)
                let temp = paths.directory.appendingPathComponent(".save-\(UUID()).vzvmsave")
                defer { unlink(temp.path) }
                try await instance.driver.savePaused(to: temp)
                guard chmod(temp.path, 0o600) == 0 else { throw posixFailure("protect saved machine") }
                manifest.savedStateDigest = try await backgroundIO {
                    let file = try FileHandle(forWritingTo: temp); defer { try? file.close() }
                    try file.synchronize()
                    return try VMManifestStore.digest(temp)
                }
                manifest.savedConfigurationDigest = try await backgroundIO { [manifest] in try Self.configDigest(manifest, paths) }
                try VMManifestStore.publishFile(temp, to: paths.saved, replacing: false)
                manifest.state = .suspendedToDisk
                try store.save(manifest, lock: instance.lock)
            }
            try await instance.driver.stopAfterSave()
            live.removeValue(forKey: id)
        default:
            if await instance.driver.machineState == .paused { try await instance.driver.resumeFromRAM() }
            try await instance.driver.gracefulShutdown()
            manifest.state = .stopped
            live.removeValue(forKey: id)
        }
        try store.save(manifest, lock: instance.lock)
        if live[id] == nil { instance.lock.release() }
        return .init(id: id, state: manifest.state)
    }

    private static func configDigest(_ manifest: VMManifest, _ paths: VMPaths) throws -> String {
        var info = stat()
        guard lstat(paths.disk.path, &info) == 0 else { throw posixFailure("fingerprint disk") }
        var parts = [manifest.id, manifest.backend, "\(manifest.cpuCount):\(manifest.memoryMiB):\(manifest.diskGiB)",
                     "\(manifest.displayWidth):\(manifest.displayHeight):\(manifest.vsockPort)", manifest.networkMAC ?? "",
                     "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"]
        for file in [paths.identifier, paths.hardware, paths.auxiliary] {
            parts.append(FileManager.default.fileExists(atPath: file.path) ? try VMManifestStore.digest(file) : "absent")
        }
        return Data(SHA256.hash(data: Data(parts.joined(separator: "\0").utf8))).base64EncodedString()
    }

    public func login(id: String) async throws {
        try enter(id); defer { busy.remove(id) }
        guard let instance = live[id], await instance.driver.machineState == .running else { throw MCLError(code: .guestAsleep, message: "Start the VM before opening its console") }
        try rejectConsole(id)
        let generation = UUID()
        consoles[id] = generation
        do { try await instance.driver.showConsole { Task { await self.consoleClosed(id, generation) } } }
        catch { consoles[id] = nil; throw error }
    }

    private func consoleClosed(_ id: String, _ generation: UUID) { if consoles[id] == generation { consoles[id] = nil } }

    public func withGuestWriteLease<Result: Sendable>(id: String, _ work: @Sendable (VsockAuthChannel) async throws -> Result) async throws -> Result {
        try enter(id); defer { busy.remove(id) }
        try rejectConsole(id)
        guard let instance = live[id] else { throw MCLError(code: .guestAsleep, message: "VM not running") }
        let status = try await snapshot(store.load(id), instance)
        guard status.state == .ready else { throw MCLError(code: status.guestSessionState == .locked ? .guestLocked : .setupRequired, message: "Guest not ready for input") }
        let connection = try await instance.driver.connectGuest()
        defer { connection.channel.close(); withExtendedLifetime(connection) {} }
        return try await work(connection.channel)
    }

    public func pair(id: String, guestPublicKey: Data) throws {
        try enter(id); defer { busy.remove(id) }
        try rejectConsole(id)
        _ = try Curve25519.Signing.PublicKey(rawRepresentation: guestPublicKey)
        let lock = try live[id]?.lock ?? store.lock(id)
        var manifest = try store.load(id)
        let pin = guestPublicKey.base64EncodedString()
        guard manifest.pairedGuestPublicKeyBase64 == nil || manifest.pairedGuestPublicKeyBase64 == pin else {
            throw MCLError(code: .unauthorized, message: "Refusing to overwrite an existing guest identity")
        }
        manifest.pairedGuestPublicKeyBase64 = pin
        try store.save(manifest, lock: lock)
    }

    public func delete(id: String) throws {
        try enter(id); defer { busy.remove(id) }
        guard live[id] == nil else { throw MCLError(code: .busy, message: "Stop the VM before deletion") }
        let lock = try store.lock(id)
        _ = try store.load(id)
        try store.delete(id, lock: lock)
    }
}
