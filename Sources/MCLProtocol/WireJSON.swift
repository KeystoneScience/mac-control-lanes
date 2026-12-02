import Foundation
import MCLContracts

enum WireJSON {
    static func decode(_ data: Data) -> JSONValue? {
        guard String(data: data, encoding: .utf8) != nil else { return nil }
        var quoted = false, escaped = false, comma = false, depth = 0
        for byte in data {
            if quoted {
                if byte < 32 { return nil }
                if escaped { escaped = false } else if byte == 92 { escaped = true } else if byte == 34 { quoted = false }
                continue
            }
            switch byte {
            case 32, 9, 10, 13: continue
            case 34: quoted = true
            case 91, 123: depth += 1; if depth > 128 { return nil }
            case 93, 125: depth -= 1; if comma || depth < 0 { return nil }
            case 0..<32: return nil
            default: break
            }
            comma = byte == 44
        }
        guard !quoted, depth == 0 else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }
}
