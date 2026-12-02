import Darwin
import Foundation
import MCLContracts

struct Diagnostics {
    let paths: RuntimePaths

    private struct Finding {
        let name: String, status: String, state: String, detail: String, next: String
        var json: JSONValue { .object(["name": .string(name), "status": .string(status), "state": .string(state), "detail": .string(detail), "next_step": .string(next)]) }
    }

    private func broker(_ socket: String) -> Finding {
        do {
            try SocketRelay.withConnection(socket) { fd in
                try SocketRelay.authenticate(fd, lane: "desktop", surface: .compact, paths: paths); try SocketRelay.ping(fd)
            }
            return Finding(name: "broker_health", status: "ok", state: "ready", detail: "Authenticated MCP ping succeeded; no tools invoked", next: "Connect with lanesctl mcp --lane desktop.")
        } catch let issue as BrokerIssue {
            return Finding(name: "broker_health", status: issue.failed ? "error" : "warning", state: issue.state, detail: issue.detail, next: issue.next)
        } catch {
            return Finding(name: "broker_health", status: "error", state: "broker_error", detail: String(describing: error), next: "Check socket ownership, MCL_STATE_DIR and the client token file, then rerun lanesctl doctor --json.")
        }
    }

    func status(_ config: LaneConfig) throws -> JSONValue {
        func names(_ keys: [String]) -> JSONValue { .array(keys.sorted().map(JSONValue.string)) }
        let socket = paths.socketPath()
        let health = broker(socket)
        let routes = try config.routes().keys.sorted() + config.entries("vms").keys.map { "vm:\($0)" }
        return .object(["component": .string("lanesctl"), "version": .string(MCLConstants.contractVersion),
                        "desktop": .bool(config.desktop), "allow_foreground": .bool(config.allowForeground), "surface": .string(config.surface.rawValue), "engine": .string(config.engine.rawValue),
                        "lanes": names(routes), "profiles": names(Array(config.entries("profiles").keys)), "workers": names(Array(config.entries("workers").keys)), "vms": names(Array(config.entries("vms").keys)), "remotes": names(Array(config.entries("remotes").keys)),
                        "broker_socket": .string(socket), "broker_socket_present": .bool(RuntimePaths.metadata(socket).map { $0.st_mode & S_IFMT == S_IFSOCK } ?? false),
                        "state": .string(health.state), "next_step": .string(health.next), "checks": .array([health.json, tabGroups().json, vm().json])])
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
        let health = broker(socket)
        if health.status == "error" { ok = false }; checks += [health.json, tabGroups().json, vm().json]
        let compatible = ["desktop", "chrome", "remote"].filter { (try? paths.compat([$0])) != nil }
        add("v1_compat", compatible.count == 3 ? "ok" : "info", compatible.isEmpty ? "v1 launchers not installed" : "Available launchers: " + compatible.joined(separator: ", "))
        let lockedUse = LockedUseTool(paths: paths).doctorFinding(stateDir: state)  // informational only; never fails doctor
        add("locked_use", lockedUse.status, lockedUse.detail)
        return .object(["ok": .bool(ok), "component": .string("lanesctl"), "state": .string(health.state), "next_step": .string(health.next), "checks": .array(checks)])
    }

    private func tabGroups() -> Finding {
        let extensionPath = paths.dataDir + "/tab-groups-extension"
        let staged: Bool = {
            guard let data = try? RuntimePaths.readFile(extensionPath + "/manifest.json", limit: 256 * 1024),
                  let json = try? JSONDecoder().decode(JSONValue.self, from: data), json["manifest_version"] == .int(3),
                  let permissions = json["permissions"]?.arrayValue, permissions.contains(.string("tabGroups")), permissions.contains(.string("nativeMessaging")),
                  let script = json["background"]?["service_worker"]?.stringValue, script.wholeMatch(of: /[a-zA-Z0-9_.\-]+\.js/) != nil else { return false }
            let worker = extensionPath + "/" + script
            return RuntimePaths.regularFile(worker) && FileManager.default.isReadableFile(atPath: worker)
        }()
        return Finding(name: "tab_groups_extension", status: staged ? "ok" : "warning", state: staged ? "tab_groups_staged" : "tab_groups_not_staged", detail: staged ? "Companion files staged; Chrome load state not checked" : "Optional companion missing or incomplete", next: staged ? "For colored groups, load unpacked \(extensionPath) in the intended Chrome profile." : "Install the optional Tab Groups companion if colored groups are needed.")
    }

    private func vm() -> Finding {
        var supported: Int32 = 0, size = MemoryLayout<Int32>.size
        #if arch(arm64)
        let capable = sysctlbyname("kern.hv_support", &supported, &size, nil, 0) == 0 && supported == 1
        #else
        let capable = false
        #endif
        let helper = paths.vmHelper != nil, available = capable && helper
        return Finding(name: "vm_support", status: available ? "ok" : "info", state: available ? "vm_supported" : "vm_unavailable", detail: "Apple Silicon hypervisor: \(capable ? "available" : "unavailable"); lanes-vm: \(helper ? "installed" : "not installed"); no VM started", next: available ? "Run lanesctl vm list to see configured VMs." : capable ? "Install the lanes-vm helper to use VM lanes." : "Use an Apple Silicon host with hypervisor support for VM lanes.")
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
