import Foundation
import MCLContracts

enum WireJSON {
    static func decode(_ data: Data) -> JSONValue? {
        data.withUnsafeBytes { raw in
            var reader = Reader(bytes: raw.bindMemory(to: UInt8.self))
            guard let value = try? reader.value(depth: 0) else { return nil }
            reader.whitespace()
            return reader.index == raw.count ? value : nil
        }
    }

    private struct Reader {
        enum Invalid: Error { case json }
        let bytes: UnsafeBufferPointer<UInt8>
        var index = 0

        var byte: UInt8? { index < bytes.count ? bytes[index] : nil }
        mutating func take(_ expected: UInt8) -> Bool {
            guard byte == expected else { return false }; index += 1; return true
        }
        mutating func whitespace() {
            while let byte, byte == 32 || byte == 10 || byte == 13 || byte == 9 { index += 1 }
        }
        mutating func literal(_ literal: StaticString, _ value: JSONValue) throws -> JSONValue {
            guard literal.withUTF8Buffer({ literal in
                guard literal.count <= bytes.count - index else { return false }
                return bytes[index..<(index + literal.count)].elementsEqual(literal)
            }) else { throw Invalid.json }
            index += literal.utf8CodeUnitCount
            return value
        }
        mutating func value(depth: Int) throws -> JSONValue {
            whitespace()
            guard let byte else { throw Invalid.json }
            switch byte {
            case 110: return try literal("null", .null)
            case 116: return try literal("true", .bool(true))
            case 102: return try literal("false", .bool(false))
            case 34: return .string(try string())
            case 45, 48...57: return try number()
            case 91 where depth < 128:
                index += 1; whitespace()
                var items: [JSONValue] = []
                if take(93) { return .array(items) }
                repeat { items.append(try value(depth: depth + 1)); whitespace() } while take(44)
                guard take(93) else { throw Invalid.json }; return .array(items)
            case 123 where depth < 128:
                index += 1; whitespace()
                var fields: [String: JSONValue] = [:]
                if take(125) { return .object(fields) }
                repeat {
                    whitespace(); let key = try string(); whitespace()
                    guard take(58) else { throw Invalid.json }
                    guard try fields.updateValue(value(depth: depth + 1), forKey: key) == nil else { throw Invalid.json }
                    whitespace()
                } while take(44)
                guard take(125) else { throw Invalid.json }; return .object(fields)
            default: throw Invalid.json
            }
        }
        mutating func string() throws -> String {
            let start = index
            guard take(34) else { throw Invalid.json }
            var escaped = false
            while let byte {
                index += 1
                switch byte {
                case 0..<32: throw Invalid.json
                case 34:
                    if escaped {
                        return try JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
                    }
                    guard let string = String(validating: bytes[(start + 1)..<(index - 1)], as: UTF8.self) else { throw Invalid.json }
                    return string
                case 92:
                    guard index < bytes.count else { throw Invalid.json }; index += 1; escaped = true
                default: break
                }
            }
            throw Invalid.json
        }
        mutating func digits() -> Bool {
            let start = index
            while let byte, (48...57).contains(byte) { index += 1 }
            return index != start
        }
        mutating func number() throws -> JSONValue {
            let start = index
            _ = take(45)
            guard take(48) || digits() else { throw Invalid.json }
            var integral = true
            if take(46) { guard digits() else { throw Invalid.json }; integral = false }
            if take(69) || take(101) {
                _ = take(43) || take(45); guard digits() else { throw Invalid.json }; integral = false
            }
            let token = String(decoding: bytes[start..<index], as: UTF8.self)
            if integral, let exact = Int64(token) { return .int(exact) }
            guard let number = Double(token), number.isFinite else { throw Invalid.json }; return .double(number)
        }
    }
}
