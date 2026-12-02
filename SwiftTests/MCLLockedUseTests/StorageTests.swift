import Darwin
import Foundation
import MCLLockedUse
import Testing

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return url
}

private func contents(_ directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
}

private func mode(_ file: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    return try #require(attributes[.posixPermissions] as? NSNumber).intValue
}

private func plist(_ value: String) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: ["comment": value], format: .binary, options: 0)
}

@Suite struct StorageTests {
    @Test func leaseMetadataRoundTripAndBound() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("records")
        let store = LeaseStore(directory: directory)
        #expect(try store.load() == nil)
        var state = LeaseStore.State(enabled: true, pausedUntilManualUnlock: true, lastRelockReason: "input observed")
        let nonces = (0...LeaseStore.spentNonceLimit).map { _ in UUID() }
        for nonce in nonces { state.recordSpent(nonce); state.recordSpent(nonce) }
        #expect(state.spentNonces == Array(nonces.dropFirst()))
        try store.save(state)
        state.enabled = false
        try store.save(state)
        #expect(try LeaseStore(directory: directory).load() == state)
        #expect(try mode(directory) == 0o700)
        #expect(try mode(directory.appendingPathComponent("lease-state.json")) == 0o600)
        #expect(try contents(directory) == ["lease-state.json"])
        state.lastRelockReason = String(repeating: "a", count: 1025)
        #expect(throws: LeaseStore.StoreError.self) { try store.save(state) }
        #expect(try store.load()?.lastRelockReason == "input observed")
    }

    @Test func rejectsUntrustedPathsAndData() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let safe = root.appendingPathComponent("state")
        let store = LeaseStore(directory: safe)
        let record = safe.appendingPathComponent("lease-state.json")
        try store.save(.init())
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: safe)
        #expect(throws: (any Error).self) { try LeaseStore(directory: alias).save(.init()) }
        #expect(throws: (any Error).self) { try LeaseStore(directory: alias.appendingPathComponent("inner")).load() }
        let insecureParent = root.appendingPathComponent("writable")
        try #require(mkdir(insecureParent.path, 0o700) == 0 && chmod(insecureParent.path, 0o777) == 0)
        #expect(throws: (any Error).self) { try LeaseStore(directory: insecureParent.appendingPathComponent("child")).load() }
        try #require(chmod(safe.path, 0o755) == 0)
        #expect(throws: (any Error).self) { try store.load() }
        try #require(chmod(safe.path, 0o700) == 0)
        try #require(chmod(record.path, 0o644) == 0)
        #expect(throws: (any Error).self) { try store.load() }
        try #require(chmod(record.path, 0o600) == 0)
        try Data("invalid".utf8).write(to: record)
        #expect(throws: DecodingError.self) { try store.load() }
        let external = root.appendingPathComponent("external")
        try FileManager.default.moveItem(at: record, to: external)
        try FileManager.default.createSymbolicLink(at: record, withDestinationURL: external)
        #expect(throws: (any Error).self) { try store.load() }
        try store.save(.init(enabled: true))
        #expect(try Data(contentsOf: external) == Data("invalid".utf8))
    }

    @Test func verifiesBaselineAndExportsWithoutChangingPolicy() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = AuthorizationDBBackup(directory: directory)
        let original = try plist("baseline"), managed = try plist("observed"), drift = try plist("external")
        #expect(try !AuthorizationDBBackup.currentOSBuild().isEmpty)
        #expect(throws: AuthorizationDBBackup.BackupError.missing) { try backup.verifiedOriginal(current: managed) }
        try backup.capture(original: original, expectedCurrent: managed)
        let archive = directory.appendingPathComponent("screensaver-baseline.json")
        let baselineBytes = try Data(contentsOf: archive)
        #expect(try mode(archive) == 0o600)
        #expect(throws: (any Error).self) { try backup.capture(original: drift, expectedCurrent: managed) }
        #expect(try Data(contentsOf: archive) == baselineBytes)
        #expect(throws: AuthorizationDBBackup.BackupError.externalDrift) { try backup.exportVerifiedRestore(current: drift) }
        #expect(throws: AuthorizationDBBackup.BackupError.buildChanged) { try backup.verifiedOriginal(current: managed, osBuild: "another-build") }
        #expect(try contents(directory) == ["screensaver-baseline.json"])
        let export = try backup.exportVerifiedRestore(current: managed)
        let oldHandle = try FileHandle(forReadingFrom: export)
        defer { try? oldHandle.close() }
        #expect(try mode(export) == 0o600)
        try backup.capture(original: drift, expectedCurrent: managed, force: true)
        #expect(try backup.exportVerifiedRestore(current: managed) == export)
        #expect(try oldHandle.readToEnd() == original)
        #expect(try Data(contentsOf: export) == drift)
        #expect(try contents(directory) == ["restored-screensaver.plist", "screensaver-baseline.json"])
    }

    @Test func refusesTamperingAndMalformedBaseline() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = AuthorizationDBBackup(directory: directory)
        let original = try plist("untouched")
        #expect(throws: AuthorizationDBBackup.BackupError.invalidPlist) {
            try backup.capture(original: Data([0]), expectedCurrent: original)
        }
        try backup.capture(original: original, expectedCurrent: original)
        let archive = directory.appendingPathComponent("screensaver-baseline.json")
        var envelope = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: archive))
        envelope["payload"] = Data("altered".utf8).base64EncodedString()
        try JSONEncoder().encode(envelope).write(to: archive)
        #expect(throws: AuthorizationDBBackup.BackupError.corrupt) { try backup.exportVerifiedRestore(current: original) }
        #expect(try contents(directory) == ["screensaver-baseline.json"])
    }

    @Test func competingBackupsCannotReplaceAWinner() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backup = AuthorizationDBBackup(directory: directory)
        let current = try plist("current")
        let attempts = try (0..<12).map { try plist("baseline-\($0)") }
        let winners = try await withThrowingTaskGroup(of: Data?.self, returning: [Data].self) { group in
            for candidate in attempts {
                group.addTask {
                    do {
                        try backup.capture(original: candidate, expectedCurrent: current)
                        return candidate
                    } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) {
                        return nil
                    }
                }
            }
            var published: [Data] = []
            for try await result in group { if let result { published.append(result) } }
            return published
        }
        #expect(try winners == [backup.verifiedOriginal(current: current)])
        #expect(try contents(directory) == ["screensaver-baseline.json"])
    }
}
