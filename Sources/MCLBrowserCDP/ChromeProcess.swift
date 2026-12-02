import Darwin
import Foundation

struct HeadlessStderrParser {
    private var line: [UInt8] = []
    private var oversized = false

    mutating func consume(_ bytes: ArraySlice<UInt8>) -> URL? {
        for byte in bytes {
            if byte == 10 {
                defer { line.removeAll(keepingCapacity: true); oversized = false }
                if !oversized, let endpoint = Self.endpoint(line) { return endpoint }
            } else if line.count < 1024 { line.append(byte) }
            else { oversized = true }
        }
        return nil
    }

    private static func endpoint(_ bytes: [UInt8]) -> URL? {
        let line = String(decoding: bytes.last == 13 ? bytes.dropLast() : bytes[...], as: UTF8.self)
        let prefix = "DevTools listening on ws://127.0.0.1:"
        guard line.hasPrefix(prefix) else { return nil }
        let address = line.dropFirst(prefix.count)
        guard let slash = address.firstIndex(of: "/") else { return nil }
        let path = address[slash...], browser = "/devtools/browser/"
        guard path.hasPrefix(browser), UUID(uuidString: String(path.dropFirst(browser.count))) != nil else { return nil }
        return ChromeEndpoint.loopback(port: String(address[..<slash]), path: String(path))
    }
}

private final class WorkerStderr: @unchecked Sendable {
    let endpoints: AsyncThrowingStream<URL, any Error>
    private let sink: AsyncThrowingStream<URL, any Error>.Continuation
    private let reader: any DispatchSourceRead
    private var parser: HeadlessStderrParser? = .init()

    init(_ handle: FileHandle) {
        (endpoints, sink) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(1))
        let descriptor = handle.fileDescriptor
        reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "mcl.worker.stderr"))
        reader.setCancelHandler { try? handle.close() }
        reader.setEventHandler { [weak self] in self?.drain(descriptor) }
        reader.activate()
    }

    private func drain(_ descriptor: Int32) {
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.read(descriptor, &bytes, bytes.count)
        if count < 0, errno == EINTR || errno == EAGAIN { return }
        guard count > 0 else { finish(); return }
        if let url = parser?.consume(bytes.prefix(count)) { parser = nil; sink.yield(url); sink.finish() }
    }

    func finish() { reader.cancel(); sink.finish(throwing: fault(.brokerUnavailable, "Headless Chrome closed stderr")) }
}

final class ChromeProcess: WorkerProcess, @unchecked Sendable {
    let processID: Int32
    private let stderr: WorkerStderr
    private let exit: AsyncStream<Void>
    private let grace: DispatchTimeInterval
    private let lock = NSLock()
    private var alive = true
    private var stopping = false
    var isRunning: Bool { lock.withLock { alive } }

    convenience init(arguments: [String]) throws {
        try self.init(executable: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", arguments: arguments, grace: .seconds(2))
    }

    init(executable: String, arguments: [String], grace: DispatchTimeInterval) throws {
        let pipe = Pipe()
        self.grace = grace
        processID = try Self.spawn(executable, arguments, stderr: pipe.fileHandleForWriting.fileDescriptor)
        try? pipe.fileHandleForWriting.close()
        stderr = WorkerStderr(pipe.fileHandleForReading)
        let (events, sink) = AsyncStream<Void>.makeStream()
        exit = events
        DispatchQueue.global(qos: .utility).async { [self] in
            while true {
                var info = siginfo_t()
                if waitid(P_PID, id_t(processID), &info, WEXITED | WNOWAIT) < 0 && errno == EINTR { continue }
                let reaped = lock.withLock {
                    var status: Int32 = 0
                    let result = waitpid(processID, &status, WNOHANG)
                    if result == processID || (result < 0 && errno == ECHILD) { alive = false }
                    return !alive
                }
                if reaped { break }
                usleep(50_000)
            }
            stderr.finish(); sink.finish()
        }
    }

    private static func spawn(_ path: String, _ arguments: [String], stderr: Int32) throws -> pid_t {
        let failure = fault(.setupRequired, "Could not launch isolated headless Chrome")
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO) == 0 else { throw failure }
        let environment = ProcessInfo.processInfo.environment.filter { ["HOME", "TMPDIR", "LANG", "LC_ALL", "PATH"].contains($0.key) }
        let argv = ([path] + arguments).map { strdup($0) }, envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { for pointer in argv + envp { free(pointer) } }
        var pid: pid_t = 0
        guard !argv.contains(nil), !envp.contains(nil),
              posix_spawn(&pid, path, &actions, &attributes, argv + [nil], envp + [nil]) == 0 else { throw failure }
        return pid
    }

    func listeningEndpoint() async throws -> URL {
        var iterator = stderr.endpoints.makeAsyncIterator()
        guard let endpoint = try await iterator.next() else { throw fault(.brokerUnavailable, "No headless Chrome endpoint") }
        return endpoint
    }

    func terminate() {
        lock.withLock {
            guard alive, !stopping else { return }
            stopping = true; _ = kill(processID, SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) { [weak self] in
                guard let self else { return }
                self.lock.withLock { if self.alive { _ = kill(self.processID, SIGKILL) } }
            }
        }
    }
    func waitForExit() async { for await _ in exit {} }
}
