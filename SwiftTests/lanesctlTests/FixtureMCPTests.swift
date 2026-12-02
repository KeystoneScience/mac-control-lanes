import Foundation
import MCLContracts
import MCLProtocol
import Testing

@Suite("lanesctl fixture stdio") struct FixtureMCPTests {
    static let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"tests","version":"1"},"capabilities":{}}}"#

    @Test func malformedInitializeDoesNotClaimSession() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let calls = [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#, Self.initialize, ""]
        let replies = try harness.run(["mcp", "--fixture", "builtin"], input: calls.joined(separator: "\n")).lines()
        #expect(replies.first?["error"]?["code"] == .int(-32602)); #expect(replies.last?["result"]?["protocolVersion"] != nil)
    }

    @Test func actualStdioRoundTripAndErrors() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let url = try harness.file("fixture.json", #"{"state":{"target":"fixture-window","nodes":[{"ref":"r1","role":"field","value":"old"}]}}"#)
        let requests = ["not json", Self.initialize, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, #"{"jsonrpc":"2.0","id":"t","method":"tools/list"}"#,
                        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"status"}}"#,
                        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"observe","arguments":{"window":"fixture-window"}}}"#,
                        #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"act","arguments":{"receipt":"fixture:fixture-window:1","steps":[{"op":"set_value","ref":"r1","value":"new"}]}}}"#,
                        #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"observe","arguments":{"window":"fixture-window"}}}"#,
                        #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"observe","arguments":{"foreground":true}}}"#,
                        #"{"jsonrpc":"2.0","id":8,"method":"nonsense"}"#, #"[]"#, #"{"jsonrpc":"2.0","id":10,"method":"ping"}"#]
        _ = try harness.file("config.toml", "not valid! (offline must not consult this file)")
        let result = try harness.run(["mcp", "--lane", "desktop", "--surface", "compact", "--engine", "native", "--fixture", url.path], input: requests.joined(separator: "\n") + "\n")
        #expect(result.code == 0); #expect(result.err.isEmpty); let lines = try result.lines(); try #require(lines.count == 11)
        #expect(lines[0]["error"]?["code"] == .int(-32700)); #expect(lines[1]["result"]?["protocolVersion"] == .string(MCLConstants.mcpProtocolVersion)); #expect(lines[2]["id"] == .string("t"))
        #expect(lines[2]["result"]?["tools"]?.arrayValue?.count == 6); #expect(lines[3]["result"]?["structuredContent"]?["fixture"] == .bool(true))
        #expect(lines[4]["result"]?["structuredContent"]?["nodes"]?.arrayValue?.first?["value"] == .string("old"))
        #expect(lines[4]["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("old") == false)
        #expect(lines[5]["result"]?["isError"] == .bool(false)); #expect(lines[6]["result"]?["structuredContent"]?["nodes"]?.arrayValue?.first?["value"] == .string("new"))
        #expect(lines[7]["error"]?["code"] == .int(-32602)); #expect(lines[8]["error"]?["code"] == .int(-32601)); #expect(lines[9]["error"]?["code"] == .int(-32600)); #expect(lines[10]["result"] == .object([:]))
    }

    @Test(arguments: [("chrome", 9), ("unified", 15), ("worker:batch", 8)]) func catalogMatchesLane(lane: String, count: Int) throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let result = try harness.run(["mcp", "--lane", lane, "--fixture", "catalog"], input: Self.initialize + "\n" + #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"# + "\n")
        #expect(result.code == 0); #expect(try result.lines().last?["result"]?["tools"]?.arrayValue?.count == count)
    }

    @Test func unterminatedFrameNeverDispatches() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let run = try harness.run(["mcp", "--fixture", "builtin"], input: Self.initialize + "\n" + #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        let replies = try run.lines(); #expect(run.code == 0); try #require(replies.count == 2)
        #expect(replies[1]["error"]?["code"] == .int(-32700)); #expect(replies[1]["id"] == .null)
    }

    @Test func oversizedFramesDrainThroughDelimiter() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let prefix = #"{"jsonrpc":"2.0","id":2,"method":"ping","params":{"padding":""#
        let suffix = #""}}"#, fill = MCPStdioServer.maxFrameBytes - prefix.utf8.count - suffix.utf8.count
        let exact = prefix + String(repeating: "x", count: fill) + suffix
        let oversized = prefix + String(repeating: "x", count: fill + 65_537) + suffix
        let ping = #"{"jsonrpc":"2.0","id":3,"method":"ping"}"#
        let run = try harness.run(["mcp", "--fixture", "builtin"], input: [exact, oversized, ping, ""].joined(separator: "\n"))
        let replies = try run.lines(); #expect(run.code == 0); try #require(replies.count == 3)
        #expect(replies[0]["id"] == .int(2)); #expect(replies[0]["result"] == .object([:]))
        #expect(replies[1]["error"] != nil); #expect(replies[1]["id"] == .null)
        #expect(replies[2]["id"] == .int(3)); #expect(replies[2]["result"] == .object([:]))
    }

    @Test func sharedValidatorRejectsBeforeCannedDispatch() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let fixture = try harness.file("calls.json", #"{"calls":{"act":"sentinel","observe":"sentinel","manage":"sentinel"}}"#)
        let calls = [
            #"{"name":"act","arguments":{"receipt":"r1","steps":{"op":"type","text":"x","chord":"a"}}}"#,
            #"{"name":"act","arguments":{"receipt":"r1","steps":{"op":"set_value","ref":"body"}}}"#,
            #"{"name":"observe","arguments":{"window":"test","foreground":true}}"#,
            #"{"name":"manage","arguments":{"op":"app.launch","app":"test","foreground":true}}"#,
            #"{"name":"observe","arguments":{"window":"test","find":{"text":"a","extra":true}}}"#,
            #"{"name":"act","arguments":{"receipt":"r1","steps":["# + Array(repeating: #"{"op":"type","text":"x"}"#, count: 9).joined(separator: ",") + "]}}"
        ]
        let requests = calls.enumerated().map { index, args in #"{"jsonrpc":"2.0","method":"tools/call","id":\#(index + 2),"params":\#(args)}"# }
        let run = try harness.run(["mcp", "--fixture", fixture.path], input: ([Self.initialize] + requests + [""]).joined(separator: "\n"))
        let replies = try run.lines(); #expect(run.code == 0); #expect(replies.count == calls.count + 1)
        #expect(!run.out.contains("sentinel")); #expect(replies.dropFirst().allSatisfy { $0["error"]?["code"] == .int(-32602) })
    }
}
