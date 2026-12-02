import Darwin
import Foundation
import MCLContracts
import Testing

/// Black-box `lanesctl locked-use` tests. None of them run as root or mutate `/Library/Security/` or the
/// authorization database; the dry-run test asserts both are unchanged afterwards.
@Suite("lanesctl locked-use") struct LockedUseCLITests {
    private static let pluginPath = "/Library/Security/SecurityAgentPlugins/MCLAuthorizationPlugin.bundle"
    private static var pluginInstalled: Bool { FileManager.default.fileExists(atPath: pluginPath) }

    @Test func statusDefaultsOffAsJSONAndText() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let json = try harness.run(["locked-use", "status", "--json"])
        #expect(json.code == 0); #expect(json.err.isEmpty)
        let status = try JSONDecoder().decode(LockedUseStatus.self, from: Data(json.out.utf8))
        #expect(!status.enabled); #expect(!status.pausedUntilManualUnlock); #expect(!status.guardianReady); #expect(status.activeLeaseID == nil)
        let text = try harness.run(["locked-use", "status"])
        #expect(text.code == 0)
        #expect(text.out.contains("Locked Use: "))
        #expect(text.out.contains("enabled: no"))
        #expect(text.out.contains("state_dir: " + harness.root.path + "/Library/Application Support/"))
        let state = harness.root.appendingPathComponent("explicit-state")
        let explicit = try harness.run(["locked-use", "status", "--state-dir", state.path])
        #expect(explicit.code == 0); #expect(explicit.out.contains("state_dir: " + state.path))
        #expect(!FileManager.default.fileExists(atPath: state.path), "status must not create state")
    }

    @Test(.enabled(if: !LockedUseCLITests.pluginInstalled && geteuid() != 0))
    func enableRefusesWithoutInstallAndDisableIsIdempotent() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let state = harness.root.appendingPathComponent("state")
        let enable = try harness.run(["locked-use", "enable", "--state-dir", state.path])
        #expect(enable.code == 1); #expect(enable.err.contains("not installed")); #expect(enable.out.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: state.path))
        let disable = try harness.run(["locked-use", "disable", "--state-dir", state.path])
        #expect(disable.code == 0); #expect(disable.out.contains("disabled"))
        let status = try harness.run(["locked-use", "status", "--json", "--state-dir", state.path]).json()
        #expect(status["enabled"] == .bool(false))
    }

    @Test(.enabled(if: geteuid() != 0))
    func installDryRunPrintsPlanWithoutMutating() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let before = try authorizationRight()
        let pluginBefore = Self.pluginInstalled
        let result = try harness.run(["locked-use", "install", "--dry-run"])
        #expect(result.code == 0, "\(result.err)")
        for needle in ["DRY RUN", "system.login.screensaver", "FB13128730", "Platform SSO", "Touch ID",
                       "/Library/Application Support/MacControlLanes/authdb-backup", "sudo lanesctl locked-use uninstall",
                       MCLConstants.lockedUseSubruleName] {
            #expect(result.out.contains(needle), "dry-run output mentions \(needle)")
        }
        // Either the exact diff (stock rule) or an explicit refusal (rule already wrapped by something else).
        #expect(result.out.contains("+ k-of-n = 1") || result.out.contains("BLOCKED:") || result.out.contains("already contains"))
        #expect(try authorizationRight() == before)
        #expect(Self.pluginInstalled == pluginBefore)
        let insecure = try harness.run(["locked-use", "install", "--dry-run", "--i-understand-adhoc-is-insecure"])
        #expect(insecure.code == 0)
    }

    @Test(.enabled(if: geteuid() != 0))
    func privilegedOperationsRequireRoot() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        for args in [["install"], ["install", "--i-understand-adhoc-is-insecure"], ["uninstall"], ["uninstall", "--force"]] {
            let result = try harness.run(["locked-use"] + args)
            #expect(result.code == 2, "\(args)"); #expect(result.err.contains("must run as root")); #expect(result.out.isEmpty)
        }
        let dry = try harness.run(["locked-use", "uninstall", "--dry-run"])
        #expect(dry.code == 0)
    }

    @Test(arguments: [
        ["locked-use"], ["locked-use", "bogus"], ["locked-use", "status", "--state-dir"], ["locked-use", "status", "--json", "--json"],
        ["locked-use", "enable", "--json"], ["locked-use", "install", "--force"], ["locked-use", "uninstall", "--i-understand-adhoc-is-insecure"],
        ["locked-use", "test-curtain", "--seconds", "0"], ["locked-use", "test-curtain", "--seconds", "31"],
        ["locked-use", "test-curtain", "--seconds", "abc"], ["locked-use", "test-curtain", "--seconds", "-1"],
        ["locked-use", "test-curtain", "extra"],
    ])
    func malformedArgumentsAreRejected(_ args: [String]) throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let result = try harness.run(args)
        #expect(result.code != 0); #expect(result.out.isEmpty)
    }

    @Test func helpAndDoctorDescribeLockedUseWithoutFailing() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let help = try harness.run(["--help"]).out
        for line in ["locked-use status", "locked-use install [--dry-run] [--i-understand-adhoc-is-insecure]", "uninstall [--dry-run] [--force]",
                     "locked-use test-curtain [--seconds N] [--capture-probe]"] {
            #expect(help.contains(line))
        }
        let doctor = try harness.run(["doctor", "--json"]).json()
        let finding = try #require(doctor["checks"]?.arrayValue?.first { $0["name"] == .string("locked_use") })
        #expect(["ok", "info"].contains(finding["status"]?.stringValue ?? ""))
        #expect(finding["detail"]?.stringValue?.contains("opt-in") == true)
    }

    private func authorizationRight() throws -> Data {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["authorizationdb", "read", "system.login.screensaver"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }
}
