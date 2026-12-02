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
