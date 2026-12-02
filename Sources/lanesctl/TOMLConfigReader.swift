import Foundation
import MCLContracts

struct LaneConfig {
    typealias Table = [String: JSONValue]
    var tables: [String: Table] = ["": [:]]
    var allowForeground = true
    var desktop = true
    var surface = MCPSurface.compact
    var engine = Engine.native

    func entries(_ group: String) -> [String: Table] {
        var result = [String: Table]()
        for (key, table) in tables where key.hasPrefix(group + ".") {
            let name = String(key.dropFirst(group.count + 1))
            if !name.contains(".") { result[name] = table }
        }
        return result
    }

    func routes() throws -> [String: [String]] {
        let prefix = tables[""]?["local_prefix"]?.stringValue ?? ""
        let stem = prefix.isEmpty ? "" : prefix + "-"
        var routes = [String: [String]]()
        func add(_ name: String, _ args: [String]) throws {
            guard routes.updateValue(args, forKey: name) == nil else { throw CLIError("Duplicate configured lane: \(name)") }
        }
        if desktop { try add(prefix.isEmpty ? "mac-desktop" : "mac-desktop-" + prefix, ["desktop"]) }
        for (id, table) in entries("profiles") {
            let alias = table["lane"]?.stringValue ?? ""
            try add(alias.isEmpty ? "chrome-" + stem + id : alias, ["chrome", id])
        }
        for id in entries("workers").keys { try add(stem + "chrome-headless-" + id, ["chrome", "--worker", id]) }
        for (id, table) in entries("remotes") {
            if table["desktop"]?.boolValue != false { try add("mac-desktop-" + id, ["remote", id, "desktop"]) }
            for profile in table["profiles"]?.arrayValue ?? [] {
                if let key = profile.stringValue { try add("chrome-" + id + "-" + key, ["remote", id, "chrome", key]) }
            }
        }
        return routes
    }
}

enum TOMLConfigReader {
    static func parse(_ source: String) throws -> LaneConfig {
        var config = LaneConfig(), section = "", pending = "", firstLine = 0, brackets = 0
        var declared = Set<String>()
        for (offset, line) in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").enumerated() {
            if pending.isEmpty { firstLine = offset + 1 }
            let error = CLIError("Invalid TOML at line \(firstLine)")
            guard line.unicodeScalars.allSatisfy({ $0 == "\t" || ($0.value >= 32 && $0.value != 127) }) else { throw error }
            let text = try stripComment(line, brackets: &brackets).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if text.isEmpty { continue }
            pending += (pending.isEmpty ? "" : " ") + text
            if brackets > 0, !pending.hasPrefix("[") { continue }
            guard brackets == 0 else { throw error }
            if pending.hasPrefix("[") {
                guard pending.last == "]" else { throw error }
                let keys = try keyPath(String(pending.dropFirst().dropLast()))
                section = keys.joined(separator: ".")
                guard declared.insert(section).inserted else { throw CLIError("Duplicate table at line \(firstLine)") }
                if ["profiles", "workers", "remotes", "vms"].contains(keys[0]), keys.count >= 2, !CLIParser.validID(keys[1]) { throw error }
                config.tables[section, default: [:]].reserveCapacity(4)
            } else {
                guard let equals = pending.firstIndex(of: "=") else { throw error }
                let keys = try keyPath(String(pending[..<equals]))
                let table = ([section].filter { !$0.isEmpty } + keys.dropLast()).joined(separator: ".")
                var prefix = section
                for part in keys.dropLast() { prefix += (prefix.isEmpty ? "" : ".") + part; declared.insert(prefix) }
                let key = keys[keys.count - 1]
                var parser = ValueParser(chars: Array(pending[pending.index(after: equals)...].unicodeScalars))
                let value: JSONValue
                do { value = try parser.read() } catch { throw error }
                parser.whitespace()
                guard parser.done, config.tables[table]?[key] == nil else { throw error }
                config.tables[table, default: [:]][key] = value
            }
            pending = ""
        }
        guard pending.isEmpty else { throw CLIError("Unterminated array at line \(firstLine)") }
        for name in config.tables.keys where name != "" {
            let keys = name.components(separatedBy: ".")
            if keys.count >= 2, ["profiles", "workers", "remotes", "vms"].contains(keys[0]), !CLIParser.validID(keys[1]) { throw CLIError("Invalid configured lane ID: \(keys[1])") }
            var prefix = ""
            for part in name.components(separatedBy: ".") {
                guard config.tables[prefix]?[part] == nil else { throw CLIError("Conflicting TOML key/table: \(name)") }
                prefix += (prefix.isEmpty ? "" : ".") + part
            }
        }
        let root = config.tables[""] ?? [:], desktop = config.tables["desktop"] ?? [:]
        func bool(_ value: JSONValue?, _ key: String) throws -> Bool {
            guard let value else { return true }
            guard let flag = value.boolValue else { throw CLIError("\(key) must be a boolean") }; return flag
        }
        config.allowForeground = try bool(desktop["allow_foreground"] ?? root["allow_foreground"], "allow_foreground")
        config.desktop = try bool(desktop["enabled"] ?? root["desktop"], "desktop")
        let v2 = config.tables["v2"] ?? [:]
        if let raw = v2["surface"] ?? root["surface"] {
            guard let surface = MCPSurface(rawValue: raw.stringValue ?? "") else { throw CLIError("surface must be compact or compat") }; config.surface = surface
        }
        if let raw = v2["engine"] ?? root["engine"] {
            switch raw.stringValue {
            case "native": config.engine = .native
            case "compat", "patchright", "playwright": config.engine = .compat
            default: throw CLIError("Unknown engine (expected native, compat, or a legacy browser engine)")
            }
        }
        if let prefix = root["local_prefix"], prefix.stringValue != "", !CLIParser.validID(prefix.stringValue ?? "") { throw CLIError("Invalid local_prefix") }
        for (id, table) in config.entries("profiles") {
            if let lane = table["lane"], lane.stringValue != "", !CLIParser.validID(lane.stringValue ?? "") { throw CLIError("Invalid lane alias for profile \(id)") }
        }
        _ = try config.routes()
        return config
    }

    private static func keyPath(_ text: String) throws -> [String] {
        let parts = text.components(separatedBy: ".").map { part in
            let key = part.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if key.count > 2, key.first == key.last, key.first == "'" || key.first == "\"" { return String(key.dropFirst().dropLast()) }
            return key
        }
        guard parts.allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9_\-]+/) != nil }) else { throw CLIError("Expected a bare TOML key or table name") }
        return parts
    }

    private static func stripComment(_ line: String, brackets: inout Int) throws -> String {
        var quote: Unicode.Scalar?, escaped = false
        for index in line.unicodeScalars.indices {
            let char = line.unicodeScalars[index]
            if escaped { escaped = false; continue }
            if char == "\\", quote == "\"" { escaped = true; continue }
            if let current = quote { if char == current { quote = nil } }
            else if char == "\"" || char == "'" { quote = char }
            else if char == "#" { return String(line.unicodeScalars[..<index]) }
            else if char == "[" { brackets += 1 }
            else if char == "]" { brackets -= 1; if brackets < 0 { throw CLIError("Unexpected closing bracket in TOML") } }
        }
        guard quote == nil else { throw CLIError("Unterminated TOML string") }; return line
    }

    private enum ParseError: Error { case invalid, incompleteArray }

    private struct ValueParser {
        let chars: [Unicode.Scalar]
        var index = 0
        var done: Bool { index == chars.count }
        mutating func whitespace() { while !done, chars[index] == " " || chars[index] == "\t" { index += 1 } }
        mutating func read(depth: Int = 0) throws -> JSONValue {
            whitespace()
            guard !done, depth < 16 else { throw ParseError.invalid }
            let start = index, char = chars[index]
            if char == "[" {
                index += 1; var items = [JSONValue]()
                while true {
                    whitespace(); guard !done else { throw ParseError.incompleteArray }
                    if chars[index] == "]" { index += 1; return .array(items) }
                    items.append(try read(depth: depth + 1)); whitespace(); guard !done else { throw ParseError.incompleteArray }
                    if chars[index] == "]" { index += 1; return .array(items) }
                    guard chars[index] == "," else { throw ParseError.invalid }; index += 1
                }
            }
            if char == "\"" || char == "'" {
                index += 1; var value = String.UnicodeScalarView()
                while !done {
                    let next = chars[index]; index += 1
                    if next == char { return .string(String(value)) }
                    if next != "\\" || char == "'" { value.append(next); continue }
                    guard !done else { throw ParseError.invalid }; let escape = chars[index]; index += 1
                    switch escape {
                    case "\"", "\\": value.append(escape)
                    case "b": value.append("\u{8}")
                    case "t": value.append("\t")
                    case "n": value.append("\n")
                    case "f": value.append("\u{c}")
                    case "r": value.append("\r")
                    case "u", "U":
                        let width = escape == "u" ? 4 : 8
                        guard chars.count - index >= width else { throw ParseError.invalid }
                        let digits = String(String.UnicodeScalarView(chars[index..<index + width]))
                        guard digits.wholeMatch(of: /[0-9a-fA-F]+/) != nil, let code = UInt32(digits, radix: 16), let scalar = Unicode.Scalar(code) else { throw ParseError.invalid }; value.append(scalar); index += width
                    default: throw ParseError.invalid
                    }
                }
                throw ParseError.invalid
            }
            while !done, ![" ", "\t", ",", "]"].contains(chars[index]) { index += 1 }
            let atom = String(String.UnicodeScalarView(chars[start..<index])); if atom == "true" { return .bool(true) }; if atom == "false" { return .bool(false) }
            let radix: Int
            if atom.wholeMatch(of: /[+\-]?(0|[1-9](_?[0-9])*)/) != nil { radix = 10 }
            else if atom.wholeMatch(of: /0x[0-9a-fA-F](_?[0-9a-fA-F])*/) != nil { radix = 16 }
            else if atom.wholeMatch(of: /0o[0-7](_?[0-7])*/) != nil { radix = 8 }
            else if atom.wholeMatch(of: /0b[01](_?[01])*/) != nil { radix = 2 }
            else { throw ParseError.invalid }
            guard let number = Int64(atom.dropFirst(radix == 10 ? 0 : 2).replacingOccurrences(of: "_", with: ""), radix: radix) else { throw ParseError.invalid }; return .int(number)
        }
    }
}
