import Testing
import Foundation
@testable import MCLContracts

@Test func jsonValueRoundTrip() throws {
    let sample: JSONValue = .object([
        "ok": .bool(true),
        "count": .int(42),
        "label": .string("Notes"),
        "items": .array([.string("a"), .null, .double(1.5)])
    ])
    let data = try JSONEncoder().encode(sample)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    #expect(decoded == sample)
    #expect(decoded["label"]?.stringValue == "Notes")
    #expect(decoded["count"]?.intValue == 42)
}

@Test func mcpErrorResultEncoding() throws {
    let err = MCLError(
        code: .foregroundDisallowed,
        message: "observe never activates UI",
        retryable: false,
        nextHint: "observe"
    )
    let result = MCPCallResult.error(err)
    #expect(result.isError == true)
    #expect(result.structuredContent?["error"]?.stringValue == "foreground_disallowed")
}

@Test func compactHandlesAreOpaqueScopedAnd128Bit() throws {
    for prefix in [Character("w"), Character("r"), Character("a"), Character("s")] {
        let handles = Set((0..<64).map { _ in CompactHandle.make(prefix) })
        #expect(handles.count == 64)
        for handle in handles {
            #expect(CompactHandle.isValid(handle, prefix: prefix))
            var encoded = String(handle.dropFirst()).replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
            #expect(Data(base64Encoded: encoded)?.count == 16)
        }
    }
    #expect(!CompactHandle.isValid("w0123456789abcdefghijkl", prefix: "r"))
    #expect(!CompactHandle.isValid("win_0123456789abcdefghijkl", prefix: "w"))
}
