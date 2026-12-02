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
        let cookies = (path("Cookies") ?? path("Network/Cookies")).flatMap { file in
            try? Self.aggregate(file, sql: """
                WITH metadata AS (SELECT lower(ltrim(host_key,'.')) AS host, last_access_utc AS access,
                  (expires_utc IS NULL OR expires_utc <= 11644473600000000 OR expires_utc >= \(nowParam)) AS active, is_persistent AS persistent FROM cookies)
                SELECT count(*), sum(active), max(access), sum(active AND persistent=0 AND access BETWEEN \(cutoffParam) AND \(nowParam))
                FROM metadata WHERE \(match)
                """, domains: domains, integers: [cutoff, ticks])
        }
        let history = path("History").flatMap { file in
            try? Self.aggregate(file, sql: """
                WITH tail AS (SELECT substr(url,instr(url,'://')+3) AS rest, last_visit_time AS visit FROM urls WHERE instr(url,'://')>0),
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

    private static func aggregate(_ file: URL, sql: String, domains: [String], integers: [Int64]) throws -> [Int64] {
        let fm = FileManager.default
        let wal = fm.fileExists(atPath: file.path + "-wal"), shm = fm.fileExists(atPath: file.path + "-shm"), journal = fm.fileExists(atPath: file.path + "-journal")
        guard !wal || shm else { throw failure(.busy) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 20) ?? Data()
        let frozenWAL = header.count == 20 && header[18] == 2 && !wal && !shm && !journal
        func run(immutable: Bool) throws -> [Int64] {
            var connection: OpaquePointer?
            let uri = file.absoluteString + "?mode=ro" + (immutable ? "&immutable=1" : "")
            let status = sqlite3_open_v2(uri, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW, nil)
            defer { sqlite3_close(connection) }
            guard status == SQLITE_OK, let connection else { throw SQLiteFailure(code: status) }
            sqlite3_busy_timeout(connection, 100)
            guard sqlite3_db_readonly(connection, "main") == 1, sqlite3_exec(connection, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF", nil, nil, nil) == SQLITE_OK else { throw failure(.securityUnverified) }
            let table = file.lastPathComponent == "Cookies" ? "cookies" : "urls"
            var schema: OpaquePointer?
            defer { sqlite3_finalize(schema) }
            let check = "SELECT EXISTS(SELECT 1 FROM pragma_table_list WHERE schema='main' AND name='\(table)' AND type='table') AND NOT EXISTS(SELECT 1 FROM pragma_table_xinfo('\(table)') WHERE hidden<>0)"
            guard sqlite3_prepare_v2(connection, check, -1, &schema, nil) == SQLITE_OK, sqlite3_step(schema) == SQLITE_ROW, sqlite3_column_int(schema, 0) == 1 else { throw failure(.securityUnverified) }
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
            for (index, value) in integers.enumerated() { sqlite3_bind_int64(statement, Int32(domains.count + index + 1), value) }
            let step = sqlite3_step(statement)
            guard step == SQLITE_ROW else { throw SQLiteFailure(code: step) }
            return (0..<sqlite3_column_count(statement)).map { sqlite3_column_int64(statement, $0) }
        }
        do { return try run(immutable: frozenWAL) }
        catch let issue as SQLiteFailure where !wal && !shm && !journal && !frozenWAL && [SQLITE_READONLY, SQLITE_CANTOPEN].contains(issue.code) { return try run(immutable: true) }
    }
    private struct SQLiteFailure: Error { let code: Int32 }
}
