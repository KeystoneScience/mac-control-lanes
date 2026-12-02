import CryptoKit
import Darwin
import Foundation

public struct AuthorizationDBBackup: Sendable {
    public enum BackupError: Error, Equatable {
        case missing, corrupt, invalidPlist, buildUnavailable, buildChanged, externalDrift
    }

    private struct Baseline: Codable {
        let version: Int
        let osBuild: String
        let original: Data
        let expectedCurrentSHA256: String
    }

    private struct Envelope: Codable {
        let payload: Data
        let sha256: String
    }

    private let files: PrivateDirectory
    private static let backupName = "screensaver-baseline.json"
    private static let restoreName = "restored-screensaver.plist"

    public init(directory: URL) { files = PrivateDirectory(url: directory) }

    public static func currentOSBuild() throws -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        var size = buffer.count
        let result = buffer.withUnsafeMutableBytes {
            sysctlbyname("kern.osversion", $0.baseAddress, &size, nil, 0)
        }
        guard result == 0, (2...buffer.count).contains(size), buffer[size - 1] == 0,
            let build = String(bytes: buffer.prefix(size - 1).map { UInt8(bitPattern: $0) }, encoding: .utf8)
        else { throw BackupError.buildUnavailable }
        return build
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func validateRight(_ data: Data) throws {
        guard !data.isEmpty, data.count <= 128 * 1024,
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
            plist is [String: Any] || plist is String
        else { throw BackupError.invalidPlist }
    }

    public func capture(original: Data, expectedCurrent: Data, osBuild: String? = nil, force: Bool = false) throws {
        try Self.validateRight(original)
        try Self.validateRight(expectedCurrent)
        let build = try osBuild ?? Self.currentOSBuild()
        guard !build.isEmpty, build.utf8.count <= 255 else { throw BackupError.buildUnavailable }
        let baseline = Baseline(version: 1, osBuild: build, original: original, expectedCurrentSHA256: Self.digest(expectedCurrent))
        let payload = try JSONEncoder().encode(baseline)
        let envelope = Envelope(payload: payload, sha256: Self.digest(payload))
        try files.write(JSONEncoder().encode(envelope), named: Self.backupName, replacing: force)
    }

    public func verifiedOriginal(current: Data, osBuild: String? = nil) throws -> Data {
        guard let data = try files.read(Self.backupName) else { throw BackupError.missing }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
            Self.digest(envelope.payload) == envelope.sha256,
            let baseline = try? JSONDecoder().decode(Baseline.self, from: envelope.payload), baseline.version == 1
        else { throw BackupError.corrupt }
        guard try baseline.osBuild == (osBuild ?? Self.currentOSBuild()) else { throw BackupError.buildChanged }
        guard baseline.expectedCurrentSHA256 == Self.digest(current) else { throw BackupError.externalDrift }
        try Self.validateRight(baseline.original)
        return baseline.original
    }

    public func exportVerifiedRestore(current: Data, osBuild: String? = nil) throws -> URL {
        let original = try verifiedOriginal(current: current, osBuild: osBuild)
        try files.write(original, named: Self.restoreName, replacing: true)
        return files.url.appendingPathComponent(Self.restoreName)
    }
}
