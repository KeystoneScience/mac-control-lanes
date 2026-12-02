import Darwin
import Foundation
import MCLContracts

struct RuntimePaths {
    let environment: [String: String]
    let home: String
    let binary: URL
    private let socketTemporaryDirectory: String

    init() {
        self.init(environment: ProcessInfo.processInfo.environment, socketTemporaryDirectory: "/tmp")
    }

    init(environment: [String: String]) {
        self.init(environment: environment, socketTemporaryDirectory: environment["TMPDIR"] ?? "/tmp")
    }

    private init(environment: [String: String], socketTemporaryDirectory: String) {
        self.environment = environment
        home = environment["HOME"] ?? NSHomeDirectory()
        binary = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        self.socketTemporaryDirectory = socketTemporaryDirectory
    }

    var configDir: String { environment["MCL_CONFIG_DIR"] ?? home + "/.config/mac-control-lanes" }
    var dataDir: String { environment["MCL_DATA_DIR"] ?? home + "/.local/share/mac-control-lanes" }

    func loadConfig(_ explicit: String? = nil) throws -> LaneConfig {
        let path = explicit ?? configDir + "/config.toml"
        guard let data = try Self.readFile(path, limit: 1024 * 1024, optional: explicit == nil) else { return LaneConfig() }
        guard let text = String(data: data, encoding: .utf8) else { throw CLIError("Config must be UTF-8") }; return try TOMLConfigReader.parse(text)
    }

    static func readFile(_ path: String, limit: Int, optional: Bool = false) throws -> Data? {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT, optional { return nil }
        guard fd >= 0 else { throw CLIError("Cannot open file: \(path)") }; defer { close(fd) }
        var info = stat(); guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { throw CLIError("Expected a regular file of at most \(limit) bytes: \(path)") }
        var data = Data()
        while true {
            guard let chunk = try SocketRelay.readSome(fd, max: min(SocketRelay.block, limit - data.count + 1)) else { continue }
            if chunk.isEmpty { return data }; data.append(chunk); guard data.count <= limit else { throw CLIError("File exceeds \(limit) bytes") }
        }
    }

    func socketPath(state: String? = nil) -> String {
        if let state = state ?? environment["MCL_STATE_DIR"] { return (state as NSString).appendingPathComponent("broker.sock") }
        let suffix = "mcl-\(geteuid())/broker.sock"
        let candidate = (socketTemporaryDirectory as NSString).appendingPathComponent(suffix)
        return candidate.hasPrefix("/") && candidate.utf8.count > MCLConstants.maxSocketPathBytes ? "/tmp/" + suffix : candidate
    }

    static func validSocketPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return path.hasPrefix("/") && !path.hasSuffix("/") && parts.count >= 2 && !parts.contains(".") && !parts.contains("..") && !path.utf8.contains(0) && path.utf8.count <= MCLConstants.maxSocketPathBytes && path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
    }

    static func metadata(_ path: String) -> stat? {
        var info = Darwin.stat(); return Darwin.lstat(path, &info) == 0 ? info : nil
    }

    static func regularFile(_ path: String) -> Bool {
        var info = Darwin.stat(); return fstatat(AT_FDCWD, path, &info, 0) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    static func privateDirectory(_ path: String) -> Bool {
        var parts = path.split(separator: "/").map(String.init)
        guard path.hasPrefix("/"), !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return false }
        if parts.first == "tmp" || parts.first == "var" { parts.insert("private", at: 0) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open("/", flags); guard fd >= 0 else { return false }; defer { close(fd) }
        for (index, part) in parts.enumerated() {
            let child = openat(fd, part, flags); guard child >= 0 else { return false }; close(fd); fd = child
            var info = stat(); guard fstat(fd, &info) == 0 else { return false }
            if index == parts.count - 1 { return info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o700 }
            guard info.st_uid == 0 || info.st_uid == geteuid(), info.st_mode & 0o022 == 0 || info.st_mode & 0o1000 != 0 else { return false }
        }
        return false
    }

    var vmHelper: String? {
        let directory = binary.deletingLastPathComponent()
        return [directory.appendingPathComponent("lanes-vm"), directory.appendingPathComponent("../Helpers/lanes-vm")]
            .map(\.standardizedFileURL.path).first { Self.regularFile($0) && FileManager.default.isExecutableFile(atPath: $0) }
    }

    func compat(_ args: [String], named lane: String? = nil) throws -> Invocation {
        guard let kind = args.first, ["desktop", "chrome", "remote"].contains(kind) else { throw CLIError("No v1 equivalent for this lane") }
        if let lane, CLIParser.validLane(lane), !lane.contains(":"), !["desktop", "chrome", "remote"].contains(lane) {
            let exact = dataDir + "/bin/agent-\(lane)-mcp"
            if FileManager.default.isExecutableFile(atPath: exact) { return Invocation(exact, []) }
        }
        let launcher = dataDir + "/bin/agent-\(kind)-mcp"
        if FileManager.default.isExecutableFile(atPath: launcher) { return Invocation(launcher, Array(args.dropFirst())) }
        let release = dataDir + "/current"
        guard FileManager.default.isExecutableFile(atPath: release + "/python.sh"), FileManager.default.isReadableFile(atPath: release + "/src/launch.py") else { throw CLIError("v1 launcher not installed: \(launcher)") }
        return Invocation(release + "/python.sh", [release + "/src/launch.py"] + args)
    }
}

struct Invocation {
    let path: String
    let args: [String]
    init(_ path: String, _ args: [String]) { self.path = path; self.args = args }

    func exec() throws -> Never {
        let strings = ([path] + args).map { strdup($0) }
        defer { strings.forEach { free($0) } }
        guard strings.allSatisfy({ $0 != nil }) else { throw CLIError("Could not allocate process arguments") }
        var argv = strings + [nil]
        let code = argv.withUnsafeMutableBufferPointer { buffer -> Int32 in
            Darwin.execv(path, buffer.baseAddress!); return errno
        }
        throw CLIError("Could not execute \(path): \(String(cString: strerror(code)))")
    }
}

struct Remote {
    let host: String
    let timeout: Int64
    let desktop: Bool
    let profiles: [String]

    init(_ table: LaneConfig.Table) throws {
        guard let host = table["ssh_host"]?.stringValue, host.utf8.count <= 253, host.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.\-]*/) != nil else { throw CLIError("ssh_host must be a verified SSH config alias") }
        guard case .int(let timeout) = table["timeout"] ?? .int(10), (1...60).contains(timeout) else { throw CLIError("SSH timeout must be 1...60 seconds") }
        guard case .bool(let desktop) = table["desktop"] ?? .bool(true), case .array(let rawProfiles) = table["profiles"] ?? .array([]) else { throw CLIError("Invalid remote desktop or profiles setting") }
        self.host = host; self.timeout = timeout; self.desktop = desktop
        profiles = try rawProfiles.map { guard let id = $0.stringValue, CLIParser.validID(id) else { throw CLIError("Invalid remote profile ID") }; return id }
    }

    func ssh(check: Bool, lane: String?) throws -> Invocation {
        let argv = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=\(timeout)", "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes", "-o", "ControlPath=none", "-o", "PermitLocalCommand=no", "--", host]
        if check { return Invocation("/usr/bin/ssh", argv + ["test", "-x", ".local/share/mac-control-lanes/bin/agent-\(desktop ? "desktop" : "chrome")-mcp"]) }
        let selected = lane ?? (desktop ? "desktop" : profiles.count == 1 ? profiles[0] : "")
        if selected == "desktop", desktop { return Invocation("/usr/bin/ssh", argv + [".local/share/mac-control-lanes/bin/agent-desktop-mcp"]) }
        guard profiles.contains(selected) else { throw CLIError("Choose an enabled remote lane with --lane") }
        return Invocation("/usr/bin/ssh", argv + [".local/share/mac-control-lanes/bin/agent-chrome-mcp", selected])
    }
}

extension LaneConfig {
    func compatArguments(_ lane: String) throws -> [String] {
        let routes = try routes()
        if let route = routes[lane] { return route }
        if lane == "desktop", desktop { return ["desktop"] }
        let parts = lane.components(separatedBy: ":"), id = parts.last ?? lane
        let group = parts.count == 2 ? parts[0] : "profile"
        if ["profile", "chrome"].contains(group), entries("profiles")[id] != nil { return ["chrome", id] }
        if group == "worker", entries("workers")[id] != nil { return ["chrome", "--worker", id] }
        if group == "remote", let table = entries("remotes")[id], try Remote(table).desktop { return ["remote", id, "desktop"] }
        throw CLIError("No configured v1 route for \(lane)")
    }
}
