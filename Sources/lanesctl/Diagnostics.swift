import Darwin
import Foundation
import MCLContracts

struct Diagnostics {
    let paths: RuntimePaths

    func status(_ config: LaneConfig) throws -> JSONValue {
        func names(_ keys: [String]) -> JSONValue { .array(keys.sorted().map(JSONValue.string)) }
        let socket = paths.socketPath()
        let routes = try config.routes().keys.sorted() + config.entries("vms").keys.map { "vm:\($0)" }
        return .object(["component": .string("lanesctl"), "version": .string(MCLConstants.contractVersion),
                        "desktop": .bool(config.desktop), "allow_foreground": .bool(config.allowForeground), "surface": .string(config.surface.rawValue), "engine": .string(config.engine.rawValue),
                        "lanes": names(routes), "profiles": names(Array(config.entries("profiles").keys)), "workers": names(Array(config.entries("workers").keys)), "vms": names(Array(config.entries("vms").keys)), "remotes": names(Array(config.entries("remotes").keys)),
                        "broker_socket": .string(socket), "broker_socket_present": .bool(RuntimePaths.metadata(socket).map { $0.st_mode & S_IFMT == S_IFSOCK } ?? false)])
    }

    func doctor(config path: String?, state: String?) -> JSONValue {
        var checks = [JSONValue](), ok = true
        func add(_ name: String, _ level: String, _ detail: String) {
            if level == "error" { ok = false }
            checks.append(.object(["name": .string(name), "status": .string(level), "detail": .string(detail)]))
        }
        do {
            let config = try paths.loadConfig(path)
            let exists = FileManager.default.fileExists(atPath: path ?? paths.configDir + "/config.toml")
            add("config", exists ? "ok" : "info", exists ? "Parsed configuration" : "No config file; using defaults")
            var invalid = [String]()
            for (id, table) in config.entries("remotes") { do { _ = try Remote(table) } catch { invalid.append(id) } }
            add("ssh_remotes", invalid.isEmpty ? "ok" : "error", invalid.isEmpty ? "\(config.entries("remotes").count) remote configurations checked (no SSH connections made)" : "Invalid remote configuration: " + invalid.sorted().joined(separator: ", "))
        } catch { add("config", "error", String(describing: error)); add("ssh_remotes", "info", "Not evaluated: invalid configuration") }
        let socket = paths.socketPath(state: state), directory = (socket as NSString).deletingLastPathComponent
        let valid = RuntimePaths.validSocketPath(socket), privateDir = RuntimePaths.privateDirectory(directory)
        add("sun_path", valid ? "ok" : "error", "\(socket.utf8.count) bytes (limit \(MCLConstants.maxSocketPathBytes)): \(socket)")
        add("socket_directory", privateDir ? "ok" : RuntimePaths.metadata(directory) == nil ? "warning" : "error", privateDir ? "Owned by this user, mode 0700" : "Missing or unsafe directory: \(directory)")
        if !valid || !privateDir { add("broker_health", "warning", "Not probed: no safe socket directory or address") }
        else if RuntimePaths.metadata(socket) == nil { add("broker_health", "warning", "Broker socket not present") }
        else {
            do {
                try SocketRelay.withConnection(socket) { fd in
                    let pairing = try SocketRelay.pairingFile(paths)
                    guard paths.environment["MCL_TOKEN_FILE"] != nil || RuntimePaths.metadata(pairing.path) != nil else {
                        add("broker_health", "info", "Accepts connections; peer UID verified. No pairing file; MCP health unverified."); return
                    }
                    try SocketRelay.authenticate(fd, lane: "desktop", surface: .compact, paths: paths); try SocketRelay.ping(fd)
                    add("broker_health", "ok", "Authenticated MCP ping succeeded; no tools invoked")
                }
            }
            catch { add("broker_health", "error", String(describing: error)) }
        }
        let extensionPath = paths.dataDir + "/tab-groups-extension"
        let staged: Bool = {
            guard let data = try? RuntimePaths.readFile(extensionPath + "/manifest.json", limit: 256 * 1024),
                  let json = try? JSONDecoder().decode(JSONValue.self, from: data), json["manifest_version"] == .int(3),
                  let permissions = json["permissions"]?.arrayValue, permissions.contains(.string("tabGroups")), permissions.contains(.string("nativeMessaging")),
                  let script = json["background"]?["service_worker"]?.stringValue, script.wholeMatch(of: /[a-zA-Z0-9_.\-]+\.js/) != nil else { return false }
            return FileManager.default.isReadableFile(atPath: extensionPath + "/" + script)
        }()
        add("tab_groups_extension", staged ? "ok" : "warning", staged ? "Companion files staged (Chrome load state not checked)" : "Optional companion not staged or incomplete")
        var supported: Int32 = 0, size = MemoryLayout<Int32>.size
        #if arch(arm64)
        let capable = sysctlbyname("kern.hv_support", &supported, &size, nil, 0) == 0 && supported == 1
        #else
        let capable = false
        #endif
        add("vm_support", capable && paths.vmHelper != nil ? "ok" : "info", "Apple Silicon hypervisor: \(capable ? "available" : "unavailable"); lanes-vm: \(paths.vmHelper == nil ? "not installed" : "installed"); no VM started")
        let compatible = ["desktop", "chrome", "remote"].filter { (try? paths.compat([$0])) != nil }
        add("v1_compat", compatible.count == 3 ? "ok" : "info", compatible.isEmpty ? "v1 launchers not installed" : "Available launchers: " + compatible.joined(separator: ", "))
        return .object(["ok": .bool(ok), "component": .string("lanesctl"), "checks": .array(checks)])
    }

    func selfTest() async throws -> JSONValue {
        let config = try TOMLConfigReader.parse("[profiles.main]\ndirectory = \"Default\"\n[vms.test]\nauto_start=false")
        let long = "/" + String(repeating: "x", count: 110)
        let fallback = RuntimePaths(environment: ["TMPDIR": long]).socketPath()
        var session = try StandaloneProviderFactory.fixture(nil, lane: "desktop")
        func roundTrip(_ request: String) async throws -> JSONValue {
            guard let response = try await session.response(Data(request.utf8)) else { throw CLIError("Missing self-test fixture response") }
            return try JSONDecoder().decode(JSONValue.self, from: response)
        }
        let initReply = try await roundTrip(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"self-test","version":"1"}}}"#)
        let catalog = try await roundTrip(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let call = try await roundTrip(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"status","arguments":{}}}"#)
        let checks = ["binary": FileManager.default.isExecutableFile(atPath: paths.binary.path), "config": config.allowForeground && config.entries("vms")["test"] != nil && config.entries("profiles")["main"] != nil,
                      "socket_guard": !RuntimePaths.validSocketPath(long + "/broker.sock") && RuntimePaths.validSocketPath(fallback) && fallback == "/tmp/mcl-\(geteuid())/broker.sock",
                      "fixture_initialize": initReply["result"]?["protocolVersion"] == .string(MCLConstants.mcpProtocolVersion), "fixture_list": catalog["result"]?["tools"]?.arrayValue?.contains { $0["name"] == .string("status") } == true,
                      "fixture_call": call["result"]?["structuredContent"]?["fixture"] == .bool(true)]
        return .object(["ok": .bool(checks.values.allSatisfy { $0 }), "component": .string("lanesctl"), "checks": .object(checks.mapValues(JSONValue.bool))])
    }
}
