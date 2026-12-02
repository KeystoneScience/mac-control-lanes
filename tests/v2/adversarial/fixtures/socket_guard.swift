import Foundation
import MCLContracts

@main struct SocketGuardProbe {
    static func main() throws {
        let home = ProcessInfo.processInfo.environment["HOME"]!
        let short = "/tmp/mcl-adversarial-short"
        let long = "/tmp/" + String(repeating: "é", count: 50)
        precondition(long.count < 100 && long.utf8.count > 100)

        let normal = RuntimePaths(environment: ["HOME": home, "TMPDIR": short]).socketPath()
        let fallback = RuntimePaths(environment: ["HOME": home, "TMPDIR": long]).socketPath()
        let baseline = RuntimePaths(environment: ["HOME": home, "TMPDIR": "/tmp"]).socketPath()
        precondition(normal.hasPrefix(short + "/"), "unexpected fallback for a bounded TMPDIR")
        precondition(fallback == baseline && !fallback.hasPrefix(long), "did not reject an overlong TMPDIR")
        precondition(RuntimePaths.validSocketPath(fallback) && fallback.utf8.count <= 100)
        let atLimit = "/tmp/" + String(repeating: "x", count: 95)
        precondition(RuntimePaths.validSocketPath(atLimit), "rejected valid 100-byte path")
        precondition(!RuntimePaths.validSocketPath(atLimit + "x"), "accepted 101-byte path")
        print("pass socket-length")
    }
}
