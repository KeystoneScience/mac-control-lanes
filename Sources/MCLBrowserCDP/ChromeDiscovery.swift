import Foundation
import MCLContracts

struct DirectoryIdentity: Sendable, Hashable {
    let device: dev_t
    let inode: ino_t
}

struct FileRevision: Sendable, Hashable {
    let inode: ino_t
    let seconds: Int
    let nanoseconds: Int
    init(_ info: stat) { inode = info.st_ino; seconds = info.st_ctimespec.tv_sec; nanoseconds = info.st_ctimespec.tv_nsec }
}

final class TrustedDirectory: Sendable {
    let descriptor: Int32
    let url: URL
    let identity: DirectoryIdentity

    static func component(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    init(_ url: URL, privateMode: Bool = false) throws {
        let path = url.path
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              path.split(separator: "/").allSatisfy({ Self.component(String($0)) }) else {
            throw fault(.securityUnverified, "Invalid Chrome directory path")
        }
        let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        var current = open("/", flags)
        guard current >= 0 else { throw fault(.securityUnverified, "Cannot open filesystem root") }
        defer { if current >= 0 { close(current) } }
        var info = stat()
        for part in path.split(separator: "/") {
            let child = openat(current, String(part), flags)
            guard child >= 0 else { throw fault(.securityUnverified, "Directory is missing or not a real directory") }
            close(current); current = child
            guard fstat(current, &info) == 0, info.st_uid == geteuid() || info.st_uid == 0,
                  info.st_mode & 0o022 == 0 || (info.st_uid == 0 && info.st_mode & 0o1000 != 0) else {
                throw fault(.securityUnverified, "Unsafe directory ancestor")
            }
        }
        guard info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              !privateMode || info.st_mode & 0o777 == 0o700 else {
            throw fault(.securityUnverified, "Directory ownership or permissions are unsafe")
        }
        var canonical = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(current, F_GETPATH, &canonical) == 0 else { throw fault(.securityUnverified, "Cannot identify directory") }
        self.identity = DirectoryIdentity(device: info.st_dev, inode: info.st_ino)
        self.descriptor = current; current = -1
        self.url = URL(fileURLWithPath: String(decoding: canonical.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), isDirectory: true)
    }

    func readFile(_ name: String, limit: Int) throws -> (Data, FileRevision) {
        guard Self.component(name) else { throw fault(.securityUnverified, "Unsafe metadata name") }
        let file = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw fault(.setupRequired, "Chrome metadata is missing or inaccessible") }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0, info.st_size <= limit else {
            throw fault(.securityUnverified, "Chrome metadata is not a trusted bounded file")
        }
        var data = Data(), buffer = [UInt8](repeating: 0, count: min(16_384, limit + 1))
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, count <= limit - data.count else { throw fault(.securityUnverified, "Invalid Chrome metadata size") }
            if count == 0 {
                var after = stat()
                guard fstat(file, &after) == 0, FileRevision(after) == FileRevision(info), after.st_size == data.count else {
                    throw fault(.staleRef, "Chrome metadata changed while reading")
                }
                return (data, FileRevision(info))
            }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    func createPrivateChild(_ name: String) throws -> TrustedDirectory {
        guard Self.component(name), mkdirat(descriptor, name, 0o700) == 0 || errno == EEXIST else {
            throw fault(.securityUnverified, "Cannot create private worker directory")
        }
        return try TrustedDirectory(url.appendingPathComponent(name), privateMode: true)
    }
    deinit { close(descriptor) }
}

public struct ChromeEndpoint: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    let identity: DirectoryIdentity
    let webSocketURL: URL
    let revision: FileRevision
    public let root: URL
    public var description: String { "Chrome endpoint (loopback)" }
    public var debugDescription: String { description }
}

public struct ProfileContextBinding: Sendable {
    public enum Evidence: Sendable {
        case explicitDefault
        /// Target and URL independently attested by a trusted, profile-specific share/launch channel.
        /// Never construct from an MCP argument or a browser-wide inventory match.
        case attestedPage(targetID: String, approvedURL: String)
    }

    public let profileDirectory: String
    let contextID: String
    let ledgerGeneration: UUID
    let directoryIdentity: DirectoryIdentity
    let requiresSingleDefault: Bool
}

public struct ChromeDiscovery: Sendable {
    public let endpoint: ChromeEndpoint
    public let profiles: [String]

    func configuredProfile(_ name: String, singleDefault: Bool) throws -> DirectoryIdentity {
        guard TrustedDirectory.component(name), profiles.contains(name),
              !singleDefault || (name == "Default" && profiles == [name]) else {
            throw fault(.securityUnverified, "Configured profile is absent or ambiguous")
        }
        let directory = try TrustedDirectory(endpoint.root.appendingPathComponent(name, isDirectory: true))
        guard directory.url.lastPathComponent == name, directory.url.deletingLastPathComponent().path == endpoint.root.path else {
            throw fault(.securityUnverified, "Profile is not the configured canonical directory")
        }
        return directory.identity
    }

    public init(userDataRoot: URL) throws {
        let directory = try TrustedDirectory(userDataRoot)
        let state = try JSONDecoder().decode(JSONValue.self, from: directory.readFile("Local State", limit: 8 << 20).0)
        guard let cache = state["profile"]?["info_cache"]?.objectValue,
              cache.keys.allSatisfy(TrustedDirectory.component) else { throw fault(.securityUnverified, "Invalid Chrome profile registry") }
        profiles = cache.keys.sorted()
        let (data, revision) = try directory.readFile("DevToolsActivePort", limit: 1024)
        guard let text = String(data: data, encoding: .utf8) else { throw fault(.securityUnverified, "Invalid endpoint metadata") }
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        guard lines.count == 2, !lines[0].isEmpty, lines[0].utf8.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(lines[0]), port > 0,
              lines[1].range(of: #"^/devtools/browser(/[a-zA-Z0-9_-]+)?$"#, options: .regularExpression) != nil,
              !lines[1].contains(where: \.isWhitespace),
              let url = URL(string: "ws://127.0.0.1:\(port)\(lines[1])") else {
            throw fault(.securityUnverified, "Invalid loopback browser endpoint")
        }
        endpoint = ChromeEndpoint(identity: directory.identity, webSocketURL: url, revision: revision, root: directory.url)
    }
}

public actor ChromeConsentCoordinator {
    public static let shared = ChromeConsentCoordinator()
    typealias Transport = any CDPTransportProtocol
    typealias Connector = @Sendable (ChromeEndpoint) async throws -> Transport
    private struct Waiter {
        let continuation: CheckedContinuation<Transport, any Error>
        let timer: Task<Void, Never>
    }
    private struct Flight {
        let nonce: UUID
        let endpoint: ChromeEndpoint
        let attempt: Task<Void, Never>
        let expiry: Task<Void, Never>
        var waiters: [UUID: Waiter] = [:]
    }
    private var flights: [DirectoryIdentity: Flight] = [:]
    private var denied: [DirectoryIdentity: Set<URL>] = [:]
    private var ready: [DirectoryIdentity: (URL, Transport)] = [:]
    private let connect: Connector
    private let sleep: CDPSleep

    init(connect: @escaping Connector = URLSessionCDPTransport.connect,
         sleep: @escaping CDPSleep = { try await Task.sleep(for: $0) }) {
        self.connect = connect; self.sleep = sleep
    }

    func connection(for endpoint: ChromeEndpoint) async throws -> any CDPTransportProtocol {
        try Task.checkCancellation()
        let root = endpoint.identity, generation = endpoint.webSocketURL
        guard denied[root]?.contains(generation) != true else { throw fault(.permissionDenied, "Chrome previously declined this connection") }
        let currentEndpoint = try ChromeDiscovery(userDataRoot: endpoint.root).endpoint
        guard currentEndpoint.identity == root, currentEndpoint.webSocketURL == generation else { throw fault(.staleRef, "Chrome endpoint has been replaced") }
        if let current = ready[root] {
            if current.0 == generation { return current.1 }
            ready[root] = nil; Task { await current.1.shutdown() }
        }
        if let active = flights[root], active.endpoint.webSocketURL != generation {
            discard(root, error: fault(.staleRef, "Chrome endpoint changed"))
        }
        let nonce: UUID
        if let active = flights[root] { nonce = active.nonce }
        else {
            nonce = UUID()
            let attempt = Task { [connect] in
                do {
                    try Task.checkCancellation()
                    let transport = try await connect(endpoint)
                    if !settle(root, nonce, .success(transport)) { await transport.shutdown() }
                } catch { _ = settle(root, nonce, .failure(error)) }
            }
            let expiry = Task { [sleep] in
                do { try await sleep(.seconds(300)) } catch { return }
                guard flights[root]?.nonce == nonce else { return }
                discard(root, error: fault(.timeout, "Shared Chrome handshake expired"))
            }
            flights[root] = Flight(nonce: nonce, endpoint: endpoint, attempt: attempt, expiry: expiry)
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = Task { [sleep] in
                    do { try await sleep(.seconds(25)) } catch { return }
                    endWait(root, nonce, id, fault(.timeout, "Still waiting for Chrome consent"))
                }
                flights[root]?.waiters[id] = Waiter(continuation: continuation, timer: timer)
            }
        } onCancel: { Task { await self.endWait(root, nonce, id, CancellationError()) } }
    }

    private func endWait(_ root: DirectoryIdentity, _ nonce: UUID, _ id: UUID, _ error: any Error) {
        guard flights[root]?.nonce == nonce, let waiter = flights[root]?.waiters.removeValue(forKey: id) else { return }
        waiter.timer.cancel(); waiter.continuation.resume(throwing: error)
    }
    private func settle(_ root: DirectoryIdentity, _ nonce: UUID, _ result: Result<Transport, any Error>) -> Bool {
        guard flights[root]?.nonce == nonce, let flight = flights.removeValue(forKey: root) else { return false }
        flight.expiry.cancel()
        switch result {
        case .success(let transport): ready[root] = (flight.endpoint.webSocketURL, transport)
        case .failure(let error) where (error as? MCLError)?.code == .permissionDenied: denied[root, default: []].insert(flight.endpoint.webSocketURL)
        default: break
        }
        for waiter in flight.waiters.values { waiter.timer.cancel(); waiter.continuation.resume(with: result) }
        return true
    }
    private func discard(_ root: DirectoryIdentity, error: MCLError) {
        guard let active = flights[root] else { return }
        active.attempt.cancel(); _ = settle(root, active.nonce, .failure(error))
    }
    public func resetRefusalAfterUserConsent(for endpoint: ChromeEndpoint) {
        denied[endpoint.identity]?.remove(endpoint.webSocketURL)
    }
    func disconnected(_ transport: any CDPTransportProtocol, for endpoint: ChromeEndpoint) {
        if let entry = ready[endpoint.identity], entry.0 == endpoint.webSocketURL, entry.1 === transport {
            ready[endpoint.identity] = nil
        }
    }
}
