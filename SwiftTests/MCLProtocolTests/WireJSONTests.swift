import Foundation
import MCLContracts
@testable import MCLProtocol
import Testing

@Suite struct WireJSONTests {
    @Test func strictUTF8GrammarAndLosslessIntegers() {
        func decode(_ text: String) -> JSONValue? { WireJSON.decode(Data(text.utf8)) }
        #expect(decode(#" [true,false,null,-9223372036854775808,9223372036854775807,1.25e-2,"é","\uD83C\uDF0D","a\n\"b"] "#) ==
            .array([.bool(true), .bool(false), .null, .int(.min), .int(.max), .double(0.0125), .string("é"), .string("🌍"), .string("a\n\"b")]))
        for invalid in ["", "[1,]", "{\"a\":1,}", "[00]", "+1", "-.1", "1.", "2e+", "1e9999", "true false", "{\"v\":0,\"v\":1}", #""\uD800""#, #""\x""#, "\"\n\""] {
            #expect(decode(invalid) == nil)
        }
        for invalid: [UInt8] in [[34, 255, 34], [34, 92, 110, 255, 34], [34, 92, 10, 34], [0, 123, 0, 125]] {
            #expect(WireJSON.decode(Data(invalid)) == nil)
        }
        for depth in [128, 129] {
            let text = String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)
            #expect((decode(text) != nil) == (depth == 128))
        }
    }
}
