import Darwin
import Foundation
import MCLContracts
import Testing

@Suite("lanesctl commands") struct CLICommandsTests {
    @Test func configExampleAndV2Tables() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("config.example.toml")
        let toml = try String(contentsOf: example, encoding: .utf8) + """

        [workers."batch"]
        label = "Night #1"
        viewport = '1440x900'
        [remotes.studio]
        ssh_host = 'studio-1'
        timeout = 8
        profiles = [
            'main', # selected remote profile
        ]
        [remotes.studio.profile_details.main]
        label = 'Remote #primary'
        [vms.test-vm]
        cpu_count = 4
        auto_start = false
        """
        let config = try harness.file("example.toml", toml)
        let result = try harness.run(["status", "--json", "--config", config.path]); #expect(result.code == 0); #expect(result.err.isEmpty)
        let report = try result.json(); #expect(report["engine"] == .string("compat")); #expect(report["surface"] == .string("compact")); #expect(report["allow_foreground"] == .bool(true))
        #expect(report["profiles"] == .array([.string("main")])); #expect(report["vms"] == .array([.string("test-vm")])); #expect(report["workers"] == .array([.string("batch")])); #expect(report["remotes"] == .array([.string("studio")]))
        #expect(report["lanes"]?.arrayValue?.contains(.string("chrome-studio-main")) == true)
        let overrides = try harness.file("override.toml", "engine='native'\nsurface='compat'\n[desktop]\nenabled=false\nallow_foreground=false")
        let overridden = try harness.run(["status", "--config", overrides.path, "--json"]).json(); #expect(overridden["desktop"] == .bool(false)); #expect(overridden["allow_foreground"] == .bool(false)); #expect(overridden["surface"] == .string("compat"))
        let defaults = try harness.run(["status", "--json"]).json(); #expect(defaults["allow_foreground"] == .bool(true)); #expect(defaults["engine"] == .string("native")); #expect(defaults["surface"] == .string("compact"))
        let migrated = try harness.file("staged.toml", "engine='patchright'\n[v2]\nengine='native'\nsurface='compat'\n")
        let staged = try harness.run(["status", "--config", migrated.path, "--json"]).json(); #expect(staged["engine"] == .string("native")); #expect(staged["surface"] == .string("compat"))
    }

    @Test func versionSelfTestAndTMPDIRGuard() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        #expect(try harness.run(["--version"]).out.contains("contract \(MCLConstants.contractVersion)"))
        #expect(try harness.run(["--self-test"]).json()["ok"] == .bool(true)); #expect(try harness.run(["--help"]).code == 0)
        let long = "/" + String(repeating: "a", count: 109)
        let report = try harness.run(["status", "--json"], env: ["TMPDIR": long]).json(); #expect(report["broker_socket"] == .string("/tmp/mcl-\(geteuid())/broker.sock"))
        let tooLong = try harness.run(["mcp", "--lane", "desktop", "--socket", "/" + String(repeating: "é", count: 50)])
        #expect(tooLong.code != 0); #expect(tooLong.out.isEmpty); #expect(tooLong.err.contains("too-long"))
    }

    @Test func doctorDistinguishesMissingUnsafeAndUnreachable() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let config = try harness.file("doctor.toml", "[remotes.studio]\nssh_host='studio'\ntimeout=10")
        func check(_ json: JSONValue, _ name: String) -> String? { json["checks"]?.arrayValue?.first { $0["name"] == .string(name) }?["status"]?.stringValue }
        let args = ["doctor", "--json", "--config", config.path, "--state-dir", harness.root.path]
        let valid = try harness.run(args); #expect(valid.code == 0); let json = try valid.json(); #expect(check(json, "socket_directory") == "ok"); #expect(check(json, "ssh_remotes") == "ok"); #expect(check(json, "broker_health") == "warning"); #expect(check(json, "vm_support") != nil); #expect(check(json, "v1_compat") != nil)
        #expect(!FileManager.default.fileExists(atPath: harness.root.appendingPathComponent("broker.sock").path))
        _ = try harness.file("doctor.toml", "[remotes.studio]\nssh_host='-oProxyCommand=no'\n"); let invalid = try harness.run(args); #expect(invalid.code != 0); #expect(try check(invalid.json(), "ssh_remotes") == "error")
        _ = try harness.file("doctor.toml", "bad = [1,,2]"); #expect(try check(harness.run(args).json(), "config") == "error")
        #expect(chmod(harness.root.path, 0o755) == 0); #expect(try check(harness.run(args).json(), "socket_directory") == "error")
    }

    @Test(arguments: ["list", "status", "create", "start", "stop", "login", "delete"])
    func vmDispatchesExactArgvAndExitCode(operation: String) throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let binary = harness.root.appendingPathComponent("lanesctl"); try FileManager.default.copyItem(at: harness.binary, to: binary)
        _ = try harness.file("lanes-vm", "#!/bin/sh\nprintf '<%s>\\n' \"$@\"\nexit 23\n", mode: 0o700)
        let result = try harness.run(["vm", operation, "--name", "two words"], binary: binary)
        #expect(result.code == 23); #expect(result.out == "<\(operation)>\n<--name>\n<two words>\n")
    }

    @Test func compatRunsExactV1Commands() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        _ = try harness.file("config.toml", "engine='patchright'\nlocal_prefix='work'\n[profiles.main]\nlane='browser-main'\n[workers.batch]\n[remotes.studio]\nssh_host='studio'\nprofiles=['main']")
        let script = "#!/bin/sh\nprintf '%s\\n' \"${0##*/}\" \"$@\"\n"
        for name in ["desktop", "chrome", "remote"] { _ = try harness.file("v1/bin/agent-\(name)-mcp", script, mode: 0o700) }
        for (lane, expected) in [("peekaboo-work", "agent-desktop-mcp\n"), ("browser-main", "agent-chrome-mcp\nmain\n"), ("work-chrome-headless-batch", "agent-chrome-mcp\n--worker\nbatch\n"), ("chrome-studio-main", "agent-remote-mcp\nstudio\nchrome\nmain\n")] {
            let result = try harness.run(["mcp", "--lane", lane, "--engine", "compat", "--surface", "compat"]); #expect(result.code == 0); #expect(result.out == expected)
        }
        try FileManager.default.removeItem(at: harness.root.appendingPathComponent("v1/bin")); _ = try harness.file("v1/current/python.sh", script, mode: 0o700); _ = try harness.file("v1/current/src/launch.py", "")
        let fallback = try harness.run(["mcp", "--lane", "worker:batch"]); #expect(fallback.code == 0); #expect(fallback.out.hasSuffix("/src/launch.py\nchrome\n--worker\nbatch\n"))
    }

    @Test func remoteCommandsValidateBeforeSSH() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        _ = try harness.file("config.toml", "[remotes.studio]\nssh_host='-oProxyCommand=oops'")
        #expect(try harness.run(["remote", "list", "--json"]).json()["remotes"] == .array([.string("studio")]))
        for action in ["check", "mcp"] { let result = try harness.run(["remote", action, "studio"]); #expect(result.code != 0); #expect(result.out.isEmpty); #expect(result.err.contains("ssh_host")) }
        _ = try harness.file("config.toml", "[remotes.studio]\nssh_host='unused'\ndesktop=false\nprofiles=['main']")
        #expect(try harness.run(["remote", "mcp", "studio", "--lane", "absent"]).err.contains("enabled remote lane"))
    }

    @Test(arguments: [["bad"], ["--version", "oops"], ["status", "--state-dir", "/tmp"], ["doctor", "--config"], ["mcp"], ["mcp", "--lane", "../bad"], ["mcp", "--lane", "x", "--engine", "bad"], ["mcp", "--lane", "x", "--surface", "bad"], ["mcp", "--lane", "x", "--fixture", "p", "--socket", "s"], ["mcp", "--lane", "x", "--engine", "compat", "--fixture", "p"], ["vm", "unknown"], ["remote", "check"], ["remote", "mcp", "-t"], ["remote", "list", "oops"], ["remote", "mcp", "studio", "--lane", "main;foo"]])
    func invalidCLI(arguments: [String]) throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }; let result = try harness.run(arguments); #expect(result.code != 0); #expect(result.out.isEmpty); #expect(!result.err.isEmpty)
    }
}
