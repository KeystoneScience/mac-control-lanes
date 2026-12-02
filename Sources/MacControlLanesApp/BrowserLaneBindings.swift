#if MCL_INTEGRATED_TRANSPORTS
import Darwin
import Foundation
import MCLBrowserCDP
import MCLBrowserEngine
import MCLContracts

struct BrowserLaneBindings: Sendable {
    private struct Profile: Decodable, Sendable {
        let root: String, directory: String
        var label: String?, explicitDefault: Bool?, attestedTargetID: String?, approvedURL: String?
    }
    private struct Worker: Decodable { var width: Int?, height: Int? }
    private struct Registry: Decodable {
        var profiles: [String: Profile]?, workers: [String: Worker]?, defaultProfile: String?, defaultWorker: String?
    }
    private let profiles: [String: Profile], workerIDs: Set<String>
    private let defaultProfile: String?, defaultWorker: String?, workers: HeadlessWorkerSupervisor?
    static let empty = Self(profiles: [:], workerIDs: [], defaultProfile: nil, defaultWorker: nil, workers: nil)

    var authReader: ChromeProfileAuthReader {
        ChromeProfileAuthReader(profiles: profiles.sorted { $0.key < $1.key }.map { id, profile in
            .init(name: profile.label ?? id, directory: URL(fileURLWithPath: profile.root).appendingPathComponent(profile.directory))
        })
    }

    static func load(directory: URL, stagingWorker: String? = nil) throws -> Self {
        let descriptor = Darwin.open(directory.appendingPathComponent("browser-lanes.json").path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        var registry: Registry
        if descriptor < 0 {
            guard errno == ENOENT else { throw invalid }
            registry = Registry()
        } else {
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0, metadata.st_uid == geteuid(), metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_mode & 0o7777 == 0o600, metadata.st_nlink == 1, (1...131072).contains(metadata.st_size),
                  let bytes = try file.read(upToCount: 131073), bytes.count == metadata.st_size else { throw invalid }
            registry = try JSONDecoder().decode(Registry.self, from: bytes)
        }
        let profiles = registry.profiles ?? [:]
        var workers = registry.workers ?? [:]
        if let stagingWorker {
            _ = try HeadlessWorkerConfiguration(id: stagingWorker)
            workers[stagingWorker] = workers[stagingWorker] ?? Worker()
            registry.defaultWorker = registry.defaultWorker ?? stagingWorker
        }
        guard profiles.count <= 64, workers.count <= 64,
              registry.defaultProfile.map({ profiles[$0] != nil }) ?? true,
              registry.defaultWorker.map({ workers[$0] != nil }) ?? true else { throw invalid }
        for (id, profile) in profiles {
            guard id.wholeMatch(of: /[a-z][a-z0-9-]{0,31}/) != nil, profile.root.hasPrefix("/"), !profile.root.utf8.contains(0),
                  !profile.directory.isEmpty, ![".", ".."].contains(profile.directory), !profile.directory.contains("/"),
                  !profile.directory.utf8.contains(0), (profile.attestedTargetID == nil) == (profile.approvedURL == nil),
                  !(profile.explicitDefault == true && profile.attestedTargetID != nil) else { throw invalid }
        }
        let workerRoot = directory.appendingPathComponent("workers", isDirectory: true)
        let configs = try workers.map { try HeadlessWorkerConfiguration(id: $0.key, width: $0.value.width ?? 1440, height: $0.value.height ?? 900) }
        if !configs.isEmpty {
            try FileManager.default.createDirectory(at: workerRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        return Self(profiles: profiles, workerIDs: Set(workers.keys), defaultProfile: registry.defaultProfile, defaultWorker: registry.defaultWorker,
                    workers: configs.isEmpty ? nil : try HeadlessWorkerSupervisor(workersRoot: workerRoot,
                        personalRoots: profiles.values.map { URL(fileURLWithPath: $0.root) }, workers: configs))
    }

    private static var invalid: MCLError { MCLError(code: .securityUnverified, message: "Invalid private browser lane registry.") }
    private var missing: MCLError { MCLError(code: .setupRequired, message: "Configure this lane in the broker's private browser-lanes.json or set MCL_HEADLESS_WORKER for a staging worker.") }

    func workerID(for lane: String) throws -> String {
        let id: String?
        if lane == "chrome-headless" { id = defaultWorker }
        else if lane.hasPrefix("worker:") { id = String(lane.dropFirst("worker:".count)) }
        else if lane.hasPrefix("chrome-headless-") { id = String(lane.dropFirst("chrome-headless-".count)) }
        else { id = nil }
        guard let id, workerIDs.contains(id) else { throw missing }
        return id
    }

    func open(context: SessionContext) async throws -> CDPBrowserBackendAdapter {
        if context.laneKind == .chromeHeadless {
            let id = try workerID(for: context.laneID)
            guard let workers else { throw missing }
            let lease = try await workers.start(workerID: id)
            do {
                let deadline = ContinuousClock.now + .seconds(8)
                while ContinuousClock.now < deadline {
                    try Task.checkCancellation()
                    if let discovery = try? ChromeDiscovery(userDataRoot: lease.profileRoot) {
                        return try await attach(discovery, profile: "Default", evidence: .explicitDefault, lease: lease,
                                                stop: { await workers.stop(lease) })
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                throw MCLError(code: .timeout, message: "Isolated worker endpoint not ready.")
            } catch { await workers.stop(lease); throw error }
        }
        guard [.chrome, .unified].contains(context.laneKind) else { throw missing }
        let id: String? = if context.laneID.hasPrefix("profile:") { String(context.laneID.dropFirst(8)) }
            else if context.laneID.hasPrefix("chrome-") { String(context.laneID.dropFirst(7)) }
            else if ["chrome", "unified"].contains(context.laneID) { defaultProfile } else { nil }
        guard let id, let profile = profiles[id] else { throw missing }
        let evidence: ProfileContextBinding.Evidence
        if profile.explicitDefault == true { evidence = .explicitDefault }
        else if let target = profile.attestedTargetID, let url = profile.approvedURL { evidence = .attestedPage(targetID: target, approvedURL: url) }
        else { throw missing }
        return try await attach(ChromeDiscovery(userDataRoot: URL(fileURLWithPath: profile.root)), profile: profile.directory, evidence: evidence)
    }

    private func attach(_ discovery: ChromeDiscovery, profile: String, evidence: ProfileContextBinding.Evidence,
                        lease: HeadlessWorkerLease? = nil, stop: @escaping @Sendable () async -> Void = {}) async throws -> CDPBrowserBackendAdapter {
        try Task.checkCancellation()
        let ledger = try await TabLedger.start(discovery: discovery, worker: lease) { _ in }
        let binding = try await ledger.resolveProfileContext(profileDirectory: profile, evidence: evidence)
        let id = try await ledger.openSession(binding: binding)
        return CDPBrowserBackendAdapter(ledger: ledger, client: id, isolatedWorker: lease != nil, stop: stop)
    }
}
#endif
