import Darwin
import Foundation
import MCLContracts
import SQLite3

public struct ChromeProfileAuthReader: Sendable {
    public struct Profile: Sendable {
        public let name: String
        public let directory: URL
        public init(name: String, directory: URL) { self.name = name; self.directory = directory }
    }

    private let profiles: [Profile]
    private let now: @Sendable () -> Date
    public init(profiles: [Profile], now: @escaping @Sendable () -> Date = { Date() }) { self.profiles = profiles; self.now = now }

    private static let aliases: [(String, [String])] = [
        ("amazon", ["amazon.com"]), ("aws", ["aws.amazon.com", "amazonaws.com"]), ("chatgpt", ["chatgpt.com", "openai.com"]),
        ("facebook", ["facebook.com", "fb.com"]), ("google", ["google.com"]), ("gmail", ["google.com"]),
        ("microsoft", ["microsoft.com", "live.com", "office.com"]), ("outlook", ["live.com", "outlook.com", "office.com"]),
        ("openai", ["openai.com", "chatgpt.com"]), ("x", ["x.com", "twitter.com"]), ("twitter", ["x.com", "twitter.com"])
    ]

    private func domains(_ site: String) throws -> (String, [String]) {
        let raw = site.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !raw.isEmpty, raw.utf8.count <= 2048 else { throw failure(.invalidRequest) }
        if let alias = Self.aliases.first(where: { $0.0 == raw }) { return alias }
        guard var host = URLComponents(string: raw.contains("://") ? raw : "https://" + raw)?.host?.lowercased() else { throw failure(.invalidRequest) }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if host.hasPrefix("www.") { host.removeFirst(4) }
        guard host.range(of: #"^[a-z0-9-]+(?:\.[a-z0-9-]+)*$"#, options: .regularExpression) != nil else { throw failure(.invalidRequest) }
        if !host.contains("."), let alias = Self.aliases.first(where: { $0.0.contains(host) || host.contains($0.0) }) { return alias }
        return (String(host.split(separator: ".")[0]), [host])
    }

    public func report(site: String, selecting: [String]? = nil) throws -> [String: JSONValue] {
        let (key, domains) = try domains(site)
        guard !profiles.isEmpty else { throw failure(.setupRequired) }
        var indices = Set(profiles.indices)
        if let selecting, !selecting.isEmpty {
            indices = []
            for query in selecting {
                let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !needle.isEmpty else { throw failure(.invalidRequest) }
                let names = profiles.map { [$0.name.lowercased(), $0.directory.lastPathComponent.lowercased()] }
                var matches = names.indices.filter { names[$0].contains(needle) }
                if matches.isEmpty { matches = names.indices.filter { names[$0].contains(where: { $0.contains(needle) }) } }
                guard matches.count == 1 else { throw failure(matches.isEmpty ? .invalidRequest : .ambiguousTarget) }
                indices.insert(matches[0])
            }
        }
        let instant = now()
        return ["site": .string(key), "matched_domains": .array(domains.map(JSONValue.string)), "metadata_only_not_live_login": .bool(true),
                "profile_count": .int(Int64(indices.count)), "profiles": .array(profiles.indices.filter(indices.contains).map { .object(inspect(profiles[$0], domains, instant)) })]
    }

    private static let epoch: Double = 11_644_473_600
    private func timestamp(_ ticks: Int64) -> JSONValue? {
        let unix = Double(ticks) / 1_000_000 - Self.epoch
        guard (0..<253402300800).contains(unix), unix > 0 else { return nil }
        return .string(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: unix)))
    }

    private func inspect(_ profile: Profile, _ domains: [String], _ now: Date) -> Arguments {
        let folder: URL
        if let resolved = realpath(profile.directory.path, nil) {
            defer { free(resolved) }
            folder = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        } else { folder = profile.directory }
        func path(_ part: String) -> URL? {
            let file = folder.appendingPathComponent(part)
            guard file.standardizedFileURL.path == file.resolvingSymlinksInPath().standardizedFileURL.path,
                  FileManager.default.fileExists(atPath: file.path) else { return nil }
            return file
        }
        let ticks = Int64((now.timeIntervalSince1970 + Self.epoch) * 1_000_000)
        let cutoff = ticks - 90 * 86400 * 1_000_000
        let match = domains.indices.map { "(host = ?\($0 + 1) OR host LIKE '%.' || ?\($0 + 1))" }.joined(separator: " OR ")
        let cutoffParam = "?\(domains.count + 1)", nowParam = "?\(domains.count + 2)"
        func cookieStore() -> URL? {
            let marker = "Network/NetworkDataMigrated"
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(marker).path) {
                return path(marker) == nil ? nil : path("Network/Cookies")
            }
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("Cookies").path) { return path("Cookies") }
            return path("Network/Cookies")
        }
        let cookies = cookieStore().flatMap { file -> [Int64]? in
            let counts = try? Self.aggregate(file, sql: """
                WITH metadata AS (SELECT lower(ltrim(host_key,'.')) AS host, last_access_utc AS access,
                  ((is_persistent=0 AND (expires_utc IS NULL OR expires_utc=0)) OR expires_utc > \(nowParam)) AS active, is_persistent AS persistent FROM cookies)
                SELECT count(*), sum(active), max(access), sum(active AND persistent=0 AND access BETWEEN \(cutoffParam) AND \(nowParam))
                FROM metadata WHERE \(match)
                """, domains: domains, integers: [cutoff, ticks])
            return cookieStore() == file ? counts : nil
        }
        let history = path("History").flatMap { file in
            try? Self.aggregate(file, sql: """
                WITH tail AS (SELECT substr(url,instr(url,'://')+3) AS rest, last_visit_time AS visit FROM urls WHERE url LIKE 'http://%' OR url LIKE 'https://%'),
                nofrag AS (SELECT substr(rest,1,instr(rest||'#','#')-1) AS part,visit FROM tail),
                noquery AS (SELECT substr(part,1,instr(part||'?','?')-1) AS part,visit FROM nofrag),
                authority AS (SELECT substr(part,1,instr(part||'/','/')-1) AS auth,lower(substr(part,instr(part||'/','/')))||'/' AS path,visit FROM noquery),
                hosts AS (SELECT substr(auth,instr(auth,'@')+1) AS hostport,path,visit FROM authority),
                metadata AS (SELECT lower(substr(hostport,1,instr(hostport||':',':')-1)) AS host,path,visit FROM hosts WHERE instr(hostport,'@')=0)
                SELECT count(*),sum(visit BETWEEN \(cutoffParam) AND \(nowParam)),max(visit),
                   sum(visit BETWEEN \(cutoffParam) AND \(nowParam) AND (instr(path,'/account/') OR instr(path,'/console/') OR instr(path,'/dashboard/') OR instr(path,'/profile/')))
                FROM metadata WHERE \(match)
                """, domains: domains, integers: [cutoff, ticks])
        }
        // A name-blind heuristic cannot reproduce PR #3's named auth-cookie signals.
        // Require independent recent account-area history and a recent active session cookie.
        let status: String
        if cookies == nil { status = "unavailable" }
        else if cookies![3] > 0 && (history?[3] ?? 0) > 0 { status = "likely_signed_in" }
        else if cookies![1] > 0 { status = "possible_session" }
        else { status = "no_recent_signal" }
        var row: Arguments = ["profile": .string(profile.name), "status": .string(status), "metadata_only_not_live_login": .bool(true)]
        if let cookies {
            row["cookie_count"] = .int(cookies[0]); row["active_cookie_count"] = .int(cookies[1])
            row["last_accessed_at"] = timestamp(cookies[2])
        }
        if let history {
            row["history_match_count"] = .int(history[0]); row["recent_history_match_count"] = .int(history[1])
            row["last_visited_at"] = timestamp(history[2])
        } else { row["history_unavailable"] = .bool(true) }
        row["last_site_activity_at"] = timestamp(max(cookies?[2] ?? 0, history?[2] ?? 0))
        return row
    }

    private struct Stamp: Equatable {
        let device: dev_t, inode: ino_t, size: off_t, seconds: Int, nanos: Int, changed: Int, changedNanos: Int
        static func read(_ path: String) throws -> Self? {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw failure(.securityUnverified)
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw failure(.securityUnverified) }
            return Self(device: info.st_dev, inode: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec,
                        nanos: info.st_mtimespec.tv_nsec, changed: info.st_ctimespec.tv_sec, changedNanos: info.st_ctimespec.tv_nsec)
        }
    }

    private static func aggregate(_ file: URL, sql: String, domains: [String], integers: [Int64]) throws -> [Int64] {
        func stamps() throws -> [Stamp?] { try ["", "-wal", "-journal"].map { try Stamp.read(file.path + $0) } }
        let before = try stamps(), shm = try Stamp.read(file.path + "-shm")
        guard before[0] != nil else { throw failure(.notApplicable) }
        var walFormat = false
        func run(_ database: URL, immutable: Bool, source: Bool) throws -> [Int64] {
            var connection: OpaquePointer?
            let uri = database.absoluteString + "?mode=ro" + (immutable ? "&immutable=1" : "")
            let status = sqlite3_open_v2(uri, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW, nil)
            defer { sqlite3_close_v2(connection) }
            guard status == SQLITE_OK, let connection else { throw SQLiteFailure(code: status) }
            guard sqlite3_busy_timeout(connection, 100) == SQLITE_OK, sqlite3_db_readonly(connection, "main") == 1 else { throw failure(.securityUnverified) }
            if source {
                var descriptor: UnsafeMutablePointer<sqlite3_file>?
                var header = [UInt8](repeating: 0, count: 20)
                guard sqlite3_file_control(connection, "main", SQLITE_FCNTL_FILE_POINTER, &descriptor) == SQLITE_OK,
                      let descriptor, let read = descriptor.pointee.pMethods?.pointee.xRead,
                      read(descriptor, &header, 20, 0) == SQLITE_OK else { throw failure(.securityUnverified) }
                walFormat = header[18] == 2 && header[19] == 2
                if walFormat && (before[1] == nil || shm == nil) { throw SQLiteFailure(code: SQLITE_READONLY) }
            }
            let pragmas = sqlite3_exec(connection, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY", nil, nil, nil)
            guard pragmas == SQLITE_OK else { throw SQLiteFailure(code: pragmas) }
            let table = file.lastPathComponent == "Cookies" ? "cookies" : "urls"
            var schema: OpaquePointer?
            defer { sqlite3_finalize(schema) }
            let check = "SELECT EXISTS(SELECT 1 FROM pragma_table_list WHERE schema='main' AND name='\(table)' AND type='table') AND NOT EXISTS(SELECT 1 FROM pragma_table_xinfo('\(table)') WHERE hidden<>0)"
            let schemaPrepare = sqlite3_prepare_v2(connection, check, -1, &schema, nil)
            guard schemaPrepare == SQLITE_OK else { throw SQLiteFailure(code: schemaPrepare) }
            let schemaStep = sqlite3_step(schema)
            guard schemaStep == SQLITE_ROW else { throw SQLiteFailure(code: schemaStep) }
            guard sqlite3_column_int(schema, 0) == 1 else { throw failure(.securityUnverified) }
            sqlite3_set_authorizer(connection, { _, action, table, column, _, source in
                if let source, !["metadata", "tail", "nofrag", "noquery", "authority", "hosts"].contains(String(cString: source)) { return SQLITE_DENY }
                switch action {
                case SQLITE_SELECT: return SQLITE_OK
                case SQLITE_FUNCTION:
                    guard let column, ["count", "sum", "max", "like", "lower", "ltrim", "instr", "substr"].contains(String(cString: column)) else { return SQLITE_DENY }
                    return SQLITE_OK
                case SQLITE_READ:
                    guard let table, let column else { return SQLITE_DENY }
                    switch (String(cString: table), String(cString: column)) {
                    case ("cookies", "host_key"), ("cookies", "expires_utc"), ("cookies", "last_access_utc"), ("cookies", "is_persistent"),
                         ("urls", "url"), ("urls", "last_visit_time"): return SQLITE_OK
                    default: return SQLITE_DENY
                    }
                default: return SQLITE_DENY
                }
            }, nil)
            var statement: OpaquePointer?
            let prepared = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            guard prepared == SQLITE_OK, let statement, sqlite3_stmt_readonly(statement) != 0 else { throw SQLiteFailure(code: prepared) }
            for (index, domain) in domains.enumerated() {
                guard sqlite3_bind_text(statement, Int32(index + 1), domain, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw failure(.internalError) }
            }
            for (index, value) in integers.enumerated() {
                guard sqlite3_bind_int64(statement, Int32(domains.count + index + 1), value) == SQLITE_OK else { throw failure(.internalError) }
            }
            let step = sqlite3_step(statement)
            guard step == SQLITE_ROW else { throw SQLiteFailure(code: step) }
            return (0..<sqlite3_column_count(statement)).map { sqlite3_column_int64(statement, $0) }
        }
        do { return try run(file, immutable: false, source: true) }
        catch let issue as SQLiteFailure where walFormat && before[2] == nil && [SQLITE_BUSY, SQLITE_LOCKED, SQLITE_READONLY, SQLITE_CANTOPEN].contains(issue.code & 0xff) {
            guard let base = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw failure(.busy) }
            defer { free(base) }
            let directory = URL(fileURLWithPath: String(cString: base), isDirectory: true).appendingPathComponent("mcl-wal-" + UUID().uuidString, isDirectory: true)
            guard mkdir(directory.path, 0o700) == 0 else { throw failure(.busy) }
            defer { try? FileManager.default.removeItem(at: directory) }
            let copy = directory.appendingPathComponent(file.lastPathComponent)
            for suffix in before[1] == nil ? [""] : ["", "-wal"] {
                guard clonefile(file.path + suffix, copy.path + suffix, UInt32(CLONE_NOFOLLOW)) == 0 else { throw failure(.busy) }
            }
            guard try stamps() == before else { throw failure(.busy) }
            return try run(copy, immutable: before[1] == nil, source: false)
        }
    }
    private struct SQLiteFailure: Error { let code: Int32 }
}
