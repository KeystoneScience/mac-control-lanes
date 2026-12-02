import Darwin
import Foundation
import MCLContracts
import Testing

struct TestFailure: Error { let reason: String; init(_ reason: String) { self.reason = reason } }
private final class BundleMarker: NSObject {}

struct CLIHarness {
    let root: URL
    let binary: URL

    init() throws {
        var directory = Bundle(for: BundleMarker.self).bundleURL
        while !FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent("lanesctl").path) {
            let parent = directory.deletingLastPathComponent()
            if directory == parent || directory.path == "/" || directory.path.isEmpty { throw TestFailure("Build the lanesctl product before running its black-box tests") }
            directory = parent
        }
        binary = directory.appendingPathComponent("lanesctl")
        root = URL(fileURLWithPath: "/tmp/lanesctl-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
    func file(_ name: String, _ content: String, mode: Int16 = 0o600) throws -> URL {
        let target = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: target); guard chmod(target.path, mode_t(mode)) == 0 else { throw TestFailure("chmod failed") }; return target
    }

    struct Running {
        let process: Process, output: URL, error: URL
        func finish() throws -> Result {
            let expiry = ProcessInfo.processInfo.systemUptime + 6
            while process.isRunning && ProcessInfo.processInfo.systemUptime < expiry { usleep(2_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit(); throw TestFailure("lanesctl did not exit") }
            process.waitUntilExit()
            return try Result(code: process.terminationStatus, out: String(contentsOf: output, encoding: .utf8), err: String(contentsOf: error, encoding: .utf8))
        }
    }

    struct Result {
        let code: Int32, out: String, err: String
        func json() throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(out.utf8)) }
        func lines() throws -> [JSONValue] { try out.split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) } }
    }

    func start(_ args: [String], input: String = "", env: [String: String] = [:], binary override: URL? = nil, inputPipe: Pipe? = nil, outputPipe: Pipe? = nil) throws -> Running {
        let key = UUID().uuidString
        let output = try file(key + ".stdout", ""), error = try file(key + ".stderr", "")
        let stdin = try FileHandle(forReadingFrom: file(key + ".stdin", input)), stdout = try FileHandle(forWritingTo: output), stderr = try FileHandle(forWritingTo: error)
        defer { try? stdin.close(); try? stdout.close(); try? stderr.close() }
        let process = Process()
        process.executableURL = override ?? binary; process.arguments = args
        process.standardInput = inputPipe?.fileHandleForReading ?? stdin; process.standardOutput = outputPipe?.fileHandleForWriting ?? stdout; process.standardError = stderr
        process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "MCL_CONFIG_DIR": root.path, "MCL_DATA_DIR": root.appendingPathComponent("v1").path, "TMPDIR": root.path, "LC_ALL": "C"].merging(env) { _, newer in newer }
        try process.run(); return Running(process: process, output: output, error: error)
    }

    func run(_ args: [String], input: String = "", env: [String: String] = [:], binary: URL? = nil) throws -> Result {
        try start(args, input: input, env: env, binary: binary).finish()
    }
}
