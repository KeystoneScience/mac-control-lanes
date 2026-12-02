import Foundation
import MCLContracts

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum Engine: String { case native, compat }

enum Command {
    case help, version, selfTest
    case status(json: Bool, config: String?)
    case doctor(json: Bool, config: String?, state: String?)
    case mcp(lane: String, surface: MCPSurface?, engine: Engine?, fixture: String?, socket: String?)
    case vm([String])
    case remote(operation: String, id: String?, lane: String?, config: String?, json: Bool)
}

enum CLIParser {
    static let usage = """
    lanesctl --version | --self-test
    lanesctl status [--json] [--config PATH]
    lanesctl doctor [--json] [--config PATH] [--state-dir PATH]
    lanesctl mcp --lane ID [--surface compact|compat] [--engine native|compat] [--fixture PATH | --socket PATH]
    lanesctl vm list|status|create|start|stop|login|delete [HELPER OPTIONS...]
    lanesctl remote list [--json] | check ID | mcp ID [--lane desktop|PROFILE] [--config PATH]
    Live MCP: set MCL_CLIENT_ID to the paired client UUID. Store its token in the private file
    $MCL_CONFIG_DIR/clients/<id>.token or set MCL_TOKEN_FILE. No automatic pairing.
    lanesctl mcp --fixture PATH [--lane ID] serves a synthetic scenario or a JSON object with optional state and canned calls. No host access.
    Use [v2] engine/surface alongside the v1 root browser engine. To delegate to a
    separately configured legacy install, point MCL_V1_CONFIG_DIR at its config directory.
    """

    static func parse(_ arguments: [String]) throws -> Command {
        guard let verb = arguments.first else { return .help }
        let tail = Array(arguments.dropFirst())
        switch verb {
        case "--help", "-h", "--version", "--self-test":
            guard tail.isEmpty else { throw CLIError("Unexpected arguments after \(verb)") }
            return verb == "--version" ? .version : verb == "--self-test" ? .selfTest : .help
        case "status", "doctor":
            let options = try Options(tail, values: verb == "doctor" ? ["--state-dir", "--config"] : ["--config"], flags: ["--json"])
            return verb == "doctor" ? .doctor(json: options.json, config: options["--config"], state: options["--state-dir"]) : .status(json: options.json, config: options["--config"])
        case "mcp":
            let options = try Options(tail, values: ["--lane", "--surface", "--engine", "--fixture", "--socket"])
            guard let lane = options["--lane"] ?? (options["--fixture"] == nil ? nil : "fixture"), validLane(lane) else { throw CLIError("mcp requires a valid --lane ID") }
            let engine = try options["--engine"].map { guard let value = Engine(rawValue: $0) else { throw CLIError("Unknown engine") }; return value }
            let surface = try options["--surface"].map { guard let value = MCPSurface(rawValue: $0) else { throw CLIError("Unknown surface") }; return value }
            if options["--fixture"] != nil, options["--socket"] != nil { throw CLIError("--fixture and --socket are mutually exclusive") }
            if engine == .compat, options["--socket"] != nil || options["--fixture"] != nil { throw CLIError("--socket and --fixture require the native engine") }
            return .mcp(lane: lane, surface: surface, engine: engine, fixture: options["--fixture"], socket: options["--socket"])
        case "vm":
            guard let op = tail.first, ["list", "status", "create", "start", "stop", "login", "delete"].contains(op) else { throw CLIError("Unknown or missing VM operation") }
            return .vm(tail)
        case "remote":
            guard let op = tail.first, ["list", "check", "mcp"].contains(op) else { throw CLIError("Unknown or missing remote operation") }
            let hasID = op != "list"
            let id = hasID ? tail.dropFirst().first : nil
            if hasID, !validID(id ?? "") { throw CLIError("remote \(op) requires a remote ID") }
            let options = try Options(Array(tail.dropFirst(hasID ? 2 : 1)), values: op == "mcp" ? ["--config", "--lane"] : ["--config"], flags: op == "list" ? ["--json"] : [])
            if let lane = options["--lane"], !validID(lane) { throw CLIError("Invalid remote lane") }
            return .remote(operation: op, id: id, lane: options["--lane"], config: options["--config"], json: options.json)
        default: throw CLIError("Unknown command; use lanesctl --help")
        }
    }

    static func validID(_ value: String) -> Bool {
        value.wholeMatch(of: /[a-z][a-z0-9\-]{0,31}/) != nil
    }

    static func validLane(_ value: String) -> Bool {
        let parts = value.components(separatedBy: ":")
        if parts.count == 1 { return value.wholeMatch(of: /[a-z][a-z0-9\-]{0,98}/) != nil }
        return parts.count == 2 && ["profile", "chrome", "worker", "vm", "remote"].contains(parts[0]) && validID(parts[1])
    }

    private struct Options {
        var entries = [String: String]()
        var json: Bool { entries["--json"] != nil }
        subscript(_ key: String) -> String? { entries[key] }
        init(_ tail: [String], values: Set<String>, flags: Set<String> = []) throws {
            var arguments = tail.makeIterator()
            while let option = arguments.next() {
                guard entries[option] == nil else { throw CLIError("Duplicate option: \(option)") }
                if flags.contains(option) { entries[option] = "true"; continue }
                guard values.contains(option), let value = arguments.next(), !value.isEmpty, !value.hasPrefix("--") else { throw CLIError("Unknown option or missing value: \(option)") }
                entries[option] = value
            }
        }
    }
}
