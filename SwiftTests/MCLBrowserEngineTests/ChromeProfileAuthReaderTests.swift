import Foundation
import MCLBrowserEngine
import MCLContracts
import SQLite3
import Testing

@Suite struct ChromeProfileAuthReaderTests {
    private let instant = Date(timeIntervalSince1970: 1_800_000_000)
    private let ticks: Int64 = 13_444_473_600_000_000
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcl-offline-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func execute(_ file: URL, _ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
    private let cookieSchema = "CREATE TABLE cookies(host_key TEXT, expires_utc INTEGER, last_access_utc INTEGER, is_persistent INTEGER)"
    private let historySchema = "CREATE TABLE urls(url TEXT, last_visit_time INTEGER)"

    @Test func offlineRouteUsesMetadataOnlyAndNeverOpensBackend() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Profile 1"), network = folder.appendingPathComponent("Network")
        try FileManager.default.createDirectory(at: network, withIntermediateDirectories: true)
        let cookies = network.appendingPathComponent("Cookies"), history = folder.appendingPathComponent("History")
        try execute(cookies, """
            \(cookieSchema); INSERT INTO cookies VALUES('.login.facebook.com',0,\(ticks),0),('fb.com',\(ticks-8),\(ticks-10),1),
            ('notfacebook.com',0,\(ticks),0),('facebook.com.evil.test',0,\(ticks),0);
            """)
        try execute(history, """
            \(historySchema); INSERT INTO urls VALUES('https://login.fb.com/dashboard/private-path?token=synthetic',\(ticks)),
            ('https://evil.test/path/facebook.com',\(ticks)),('https://facebook.com@evil.test/profile',\(ticks)),
            ('https://fb.com.evil.test/',\(ticks)),('https://facebook.com:443/old',\(ticks-100*86400*1000000));
            """)
        let reader = ChromeProfileAuthReader(profiles: [.init(name: "Work", directory: folder)], now: { instant })
        let engine = CompactBrowserEngine(projector: FixtureProjector(), authReader: reader) { _ in
            Issue.record("offline auth opened a browser session"); throw CocoaError(.featureUnsupported)
        }
        let args: Fields = ["site": .string("Facebook"), "profiles": .array([.string("work")])]
        let result = await engine.handleBrowserTool(name: "chrome_profile_auth_status", arguments: args, context: .init(clientID: "test", laneID: "work", laneKind: .chrome))
        let row = try #require(result.structuredContent?["profiles"]?.arrayValue?.first)
        #expect(result.content == [.text("metadata_only_not_live_login")])
        #expect(result.structuredContent?["metadata_only_not_live_login"] == .bool(true))
        #expect(row["status"] == .string("likely_signed_in")); #expect(row["cookie_count"] == .int(2)); #expect(row["active_cookie_count"] == .int(1))
        #expect(row["history_match_count"] == .int(2)); #expect(row["recent_history_match_count"] == .int(1)); #expect(row["last_accessed_at"] == .string("2027-01-15T08:00:00Z"))
        #expect(row["metadata_only_not_live_login"] == .bool(true)); #expect(!String(describing: result).contains("private-path"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: network.path) == ["Cookies"])
        let denied = await engine.handleBrowserTool(name: "chrome_profile_auth_status", arguments: args, context: .init(clientID: "test", laneID: "worker", laneKind: .chromeHeadless))
        #expect(denied.structuredContent?["error"] == .string("permission_denied"))
    }

    @Test func noSignalMissingLockedAndSecretBackedViews() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let cookies = folder.appendingPathComponent("Cookies")
        let reader = ChromeProfileAuthReader(profiles: [.init(name: "Test", directory: folder)], now: { instant })
        func row() throws -> JSONValue { try #require(reader.report(site: "example.test")["profiles"]?.arrayValue?.first) }
        #expect(try row()["status"] == .string("unavailable"))
        #expect(try row()["cookie_count"] == nil && row()["last_site_activity_at"] == nil)
        try execute(cookies, "\(cookieSchema); INSERT INTO cookies VALUES('.example.test',\(ticks-1),\(ticks-1),0);")
        #expect(try row()["status"] == .string("no_recent_signal")); #expect(try row()["history_unavailable"] == .bool(true))
        try execute(cookies, "INSERT INTO cookies VALUES('example.test',\(ticks+1),\(ticks),1);")
        #expect(try row()["status"] == .string("possible_session"))
        var locker: OpaquePointer?
        #expect(sqlite3_open(cookies.path, &locker) == SQLITE_OK); defer { sqlite3_close(locker) }
        #expect(sqlite3_exec(locker, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
        #expect(try row()["status"] == .string("unavailable"))
        #expect(sqlite3_exec(locker, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        try execute(cookies, "DROP TABLE cookies; CREATE TABLE trap(encrypted_value TEXT); INSERT INTO trap VALUES('do-not-disclose'); CREATE VIEW cookies AS SELECT encrypted_value AS host_key, 0 AS is_persistent, 0 AS expires_utc, 0 AS last_access_utc FROM trap;")
        #expect(try row()["status"] == .string("unavailable")); #expect(!(try String(describing: row())).contains("do-not-disclose"))
    }

    @Test func registryOrderFriendlyNamesAndDomainAliases() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let reader = ChromeProfileAuthReader(profiles: [.init(name: "Work A", directory: folder.appendingPathComponent("Profile 1")), .init(name: "Work B", directory: folder.appendingPathComponent("Default"))])
        let report = try reader.report(site: "AWS", selecting: ["default", "profile 1"])
        #expect(report["profiles"]?.arrayValue?.compactMap { $0["profile"] } == [.string("Work A"), .string("Work B")])
        #expect(report["matched_domains"] == .array([.string("aws.amazon.com"), .string("amazonaws.com")]))
        #expect(throws: MCLError.self) { try reader.report(site: "AWS", selecting: ["Work"]) }
    }

    @Test func committedWALIsNotIgnoredAndImmutableCopyStaysOffline() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let cookies = folder.appendingPathComponent("Cookies")
        var writer: OpaquePointer?
        #expect(sqlite3_open(cookies.path, &writer) == SQLITE_OK); defer { sqlite3_close(writer) }
        #expect(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; \(cookieSchema); PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO cookies VALUES('example.test',0,\(ticks),0);", nil, nil, nil) == SQLITE_OK)
        let reader = ChromeProfileAuthReader(profiles: [.init(name: "WAL", directory: folder)], now: { instant })
        #expect(try reader.report(site: "example.test")["profiles"]?.arrayValue?.first?["status"] == .string("possible_session"))
        #expect(sqlite3_exec(writer, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_close(writer) == SQLITE_OK); writer = nil
        let frozen = folder.appendingPathComponent("frozen")
        try FileManager.default.createDirectory(at: frozen, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: cookies, to: frozen.appendingPathComponent("Cookies"))
        let copy = ChromeProfileAuthReader(profiles: [.init(name: "Static", directory: frozen)], now: { instant })
        #expect(try copy.report(site: "example.test")["profiles"]?.arrayValue?.first?["cookie_count"] == .int(1))
        #expect(try FileManager.default.contentsOfDirectory(atPath: frozen.path) == ["Cookies"])
    }
}
