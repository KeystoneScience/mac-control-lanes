import Foundation
import MCLContracts

public struct HeadlessWorkerConfiguration: Sendable {
    public let id: String
    public let width: Int
    public let height: Int

    public init(id: String, width: Int = 1440, height: Int = 900) throws {
        guard id.range(of: #"\A[a-z][a-z0-9-]{0,31}\z"#, options: .regularExpression) != nil,
              (1...16_384).contains(width), (1...16_384).contains(height) else {
            throw fault(.invalidRequest, "Invalid worker ID or viewport")
        }
        self.id = id; self.width = width; self.height = height
    }
}

public final class HeadlessWorkerLease: Sendable {
    public let workerID: String
    public let profileRoot: URL
    fileprivate let nonce: UUID
    let listeningURL: URL
    let priorEndpoint: FileRevision?
    let processID: Int32
    private let alive: @Sendable () -> Bool
    fileprivate init(id: String, nonce: UUID, url: URL, root: URL, prior: FileRevision?, process: any WorkerProcess) {
        self.nonce = nonce; listeningURL = url
        workerID = id; profileRoot = root; priorEndpoint = prior; processID = process.processID; alive = { process.isRunning }
    }
    var isRunning: Bool { alive() }
}

protocol WorkerProcess: Sendable {
    var processID: Int32 { get }
    var isRunning: Bool { get }
    func listeningEndpoint() async throws -> URL
    func waitForExit() async
    func terminate()
}

public actor HeadlessWorkerSupervisor {
    typealias Launcher = @Sendable ([String]) throws -> any WorkerProcess
    private struct Running {
        let nonce: UUID
        let process: any WorkerProcess
        let watcher: Task<Void, Never>
    }
    private let workersRoot: URL
    private let personalRoots: [URL]
    private let configurations: [String: HeadlessWorkerConfiguration]
    private let launch: Launcher
    private let startupTimeout: Duration
    private var running: [String: Running] = [:]

    public init(workersRoot: URL, personalRoots: [URL], workers: [HeadlessWorkerConfiguration]) throws {
        try self.init(workersRoot: workersRoot, personalRoots: personalRoots, workers: workers, launch: ChromeProcess.init)
    }

    init(workersRoot: URL, personalRoots: [URL], workers: [HeadlessWorkerConfiguration], startupTimeout: Duration = .seconds(25), launch: @escaping Launcher) throws {
        self.workersRoot = workersRoot
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        self.personalRoots = personalRoots + ["Google/Chrome", "Google/Chrome Beta", "Google/Chrome Dev", "Google/Chrome Canary", "Chromium"].map { home.appendingPathComponent($0) }
        guard Set(workers.map(\.id)).count == workers.count else { throw fault(.invalidRequest, "Duplicate worker ID") }
        configurations = Dictionary(uniqueKeysWithValues: workers.map { ($0.id, $0) })
        self.launch = launch
        self.startupTimeout = startupTimeout
    }

    private static func pathKey(_ url: URL) -> [String] {
        var parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map {
            $0.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        if parts.starts(with: ["/", "system", "volumes", "data"]) { parts.removeSubrange(1...3) }
        if parts.count > 2, parts[1] == "private", ["tmp", "var", "etc"].contains(parts[2]) { parts.remove(at: 1) }
        return parts
    }

    public func start(workerID: String) async throws -> HeadlessWorkerLease {
        try Task.checkCancellation()
        guard let config = configurations[workerID] else { throw fault(.invalidRequest, "Worker is not configured") }
        guard running[workerID] == nil else { throw fault(.busy, "Worker already has a writer") }
        let candidate = Self.pathKey(workersRoot)
        guard personalRoots.allSatisfy({
            let personal = Self.pathKey($0)
            return !candidate.starts(with: personal) && !personal.starts(with: candidate)
        }) else { throw fault(.securityUnverified, "Worker directory overlaps a personal Chrome root") }
        let base = try TrustedDirectory(workersRoot, privateMode: true)
        let worker = try base.createPrivateChild(workerID)
        guard flock(worker.descriptor, LOCK_EX | LOCK_NB) == 0 else { throw fault(.busy, "Worker directory is locked") }
        let profile = try worker.createPrivateChild("profile")
        var metadata = stat()
        guard fstatat(profile.descriptor, "SingletonLock", &metadata, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw fault(.busy, "Chrome still has a singleton lock in the worker profile")
        }
        for name in ["Local State", "Default"] {
            if fstatat(profile.descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 {
                let expected = name == "Default" ? S_IFDIR : S_IFREG
                guard metadata.st_uid == geteuid(), metadata.st_mode & S_IFMT == expected, metadata.st_mode & 0o022 == 0,
                      name == "Default" || metadata.st_nlink == 1 else { throw fault(.securityUnverified, "Unsafe worker profile metadata") }
            } else if errno != ENOENT { throw fault(.securityUnverified, "Cannot verify worker profile metadata") }
        }
        let exists = fstatat(profile.descriptor, "DevToolsActivePort", &metadata, AT_SYMLINK_NOFOLLOW) == 0
        guard exists ? (metadata.st_mode & S_IFMT == S_IFREG && metadata.st_uid == geteuid() && metadata.st_nlink == 1) : errno == ENOENT else {
            throw fault(.securityUnverified, "Unsafe worker endpoint file")
        }
        let process = try launch(["--headless=new", "--window-size=\(config.width),\(config.height)",
                                  "--user-data-dir=\(profile.url.path)", "--profile-directory=Default", "--remote-debugging-address=127.0.0.1",
                                  "--remote-debugging-port=0", "--no-first-run", "--no-default-browser-check", "--disable-background-networking", "about:blank"])
        let nonce = UUID()
        let watcher = Task { [weak self, worker] in
            await process.waitForExit()
            _ = flock(worker.descriptor, LOCK_UN)
            await self?.exited(workerID, nonce: nonce)
        }
        running[workerID] = Running(nonce: nonce, process: process, watcher: watcher)
        do {
            let url = try await withThrowingTaskGroup(of: URL.self) { group in
                group.addTask { try await process.listeningEndpoint() }
                group.addTask { [startupTimeout] in
                    try await Task.sleep(for: startupTimeout); throw fault(.timeout, "Headless Chrome did not announce its endpoint")
                }
                defer { group.cancelAll() }
                guard let url = try await group.next() else { throw CancellationError() }
                return url
            }
            try Task.checkCancellation()
            guard process.isRunning, running[workerID]?.nonce == nonce else { throw fault(.brokerUnavailable, "Headless Chrome exited during startup") }
            return HeadlessWorkerLease(id: workerID, nonce: nonce, url: url, root: profile.url, prior: exists ? FileRevision(metadata) : nil, process: process)
        } catch { process.terminate(); await watcher.value; try Task.checkCancellation(); throw error }
    }

    private func exited(_ id: String, nonce: UUID) {
        if running[id]?.nonce == nonce { running[id] = nil }
    }

    public func stop(_ lease: HeadlessWorkerLease) async {
        guard let active = running[lease.workerID], active.nonce == lease.nonce else { return }
        active.process.terminate(); await active.watcher.value
    }
    deinit { for active in running.values { active.process.terminate() } }
}
