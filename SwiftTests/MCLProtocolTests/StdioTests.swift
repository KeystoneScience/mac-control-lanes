import Foundation
import MCLContracts
import MCLProtocol
import Testing

private actor SessionLog {
    var frames: [Data] = [], calls: [String] = []
    func write(_ data: Data) { frames.append(data) }
    func called(_ name: String) { calls.append(name) }
}

@Suite struct StdioTests {
    private let initialize = #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"test","version":"1"},"capabilities":{}}}"#
    private let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
    private let list = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
    private let ping = #"{"jsonrpc":"2.0","id":"ping","method":"ping"}"#
    private let call = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"status"}}"#

    private func session(_ lines: [String], lane: LaneKind = .desktop, terminated: Bool = true,
                         methods: [String: MCPStdioServer.MethodHandler] = [:]) async throws -> ([Data], [String]) {
        let log = SessionLog(), data = Data((lines.joined(separator: "\n") + (terminated ? "\n" : "")).utf8)
        let stream = AsyncStream<Data> { continuation in
            continuation.yield(data.prefix(1)); continuation.yield(data.dropFirst().prefix(75)); continuation.yield(data.dropFirst(76)); continuation.finish()
        }
        try await MCPStdioServer(context: .init(clientID: "test", laneID: "lane", laneKind: lane), methods: methods) { name, _, _ in
            await log.called(name); return .text("ok")
        }.run(input: stream) { await log.write($0) }
        return await (log.frames, log.calls)
    }

    @Test func completeInMemoryRoundTripAndWireSizes() async throws {
        for (lane, count) in [(LaneKind.desktop, 6), (.chrome, 9)] {
            let tool = lane == .desktop ? "status" : "browser_close"
            let (frames, calls) = try await session([initialize, initialized, list, call.replacingOccurrences(of: "status", with: tool), ping, "{not json"], lane: lane)
            #expect(frames.allSatisfy { $0.last == 10 && !$0.dropLast().contains(10) })
            #expect(calls == [tool]); #expect(frames.count == 5)
            let values = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
            func response(_ id: JSONValue) -> JSONValue? { values.first { $0["id"] == id } }
            #expect(response(.int(0))?["result"]?["protocolVersion"] == .string("2025-11-25"))
            #expect(response(.int(0))?["result"]?["instructions"] == .string(CompactCatalog.instructions))
            #expect(response(.int(1))?["result"]?["tools"]?.arrayValue?.count == count)
            #expect(response(.int(2))?["result"]?["content"]?.arrayValue?.first?["text"] == .string("ok"))
            #expect(response(.string("ping"))?["result"] == .object([:]))
            #expect(response(.null)?["error"]?["code"] == .int(-32700))
            let index = try #require(values.firstIndex { $0["id"] == .int(1) })
            print("\(lane.rawValue) tools/list UTF-8 bytes (id=1, excluding LF): \(frames[index].count - 1)")
        }
    }

    @Test func protocolErrorsAndPreDispatchVeto() async throws {
        let invalidCall = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"observe","arguments":{"foreground":true}}}"#
        let (frames, calls) = try await session([list, initialize, initialized, "[]", #"{"jsonrpc":"2.0","id":4,"method":"unknown"}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":[]}"#, invalidCall, invalidCall.replacingOccurrences(of: "observe", with: "not_listed"),
            #"{"jsonrpc":"2.0","method":"ignored"}"#, #"{"invalid":true,}"#])
        let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.compactMap { $0["error"]?["code"]?.intValue } == [-32600, -32600, -32601, -32602, -32602, -32700])
        #expect(replies.contains { $0["result"]?["isError"] == .bool(true) && $0["result"]?["structuredContent"]?["error"] == .string("foreground_disallowed") })
        #expect(calls.isEmpty)
    }

    @Test func stdioWritesOnlyProtocolBytesToInjectedPipe() async throws {
        let input = Pipe(), output = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data((ping + "\n").utf8)); try input.fileHandleForWriting.close()
        try await MCPStdioServer(context: .init(clientID: "c", laneID: "d", laneKind: .desktop)) { _, _, _ in .text("") }
            .runStdio(input: input.fileHandleForReading, output: output.fileHandleForWriting)
        try output.fileHandleForWriting.close()
        #expect(try output.fileHandleForReading.readToEnd() == Data("{\"id\":\"ping\",\"jsonrpc\":\"2.0\",\"result\":{}}\n".utf8))
    }

    @Test func unterminatedToolCallNeverReachesHandler() async throws {
        for finalLine in [call, String(call.dropLast())] {
            let (frames, calls) = try await session([initialize, initialized, finalLine], terminated: false)
            let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
            #expect(calls.isEmpty)
            #expect(replies.map { $0["id"] } == [.int(0), .null])
            #expect(replies.last?["error"]?["code"] == .int(-32700))
        }
    }

    @Test func exactFrameLimitExcludesDelimiterAndRecoversAfterOneExtraByte() async throws {
        let padding = String(repeating: " ", count: MCPStdioServer.maxFrameBytes - ping.utf8.count)
        let (frames, _) = try await session([padding + ping, padding + ping + " ", ping])
        let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        let success = JSONValue.object(["id": .string("ping"), "jsonrpc": .string("2.0"), "result": .object([:])])
        #expect(replies.count == 3)
        #expect(replies.first == success && replies.last == success)
        let fault = try #require(replies.first { $0["id"] == .null })
        #expect(fault["jsonrpc"] == .string("2.0") && fault["error"]?["code"] == .int(-32600))
    }

    @Test func customMethodsAreOptInAndRequireInitialization() async throws {
        func request(_ id: Int, _ method: String) -> String {
            #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{"turn":42}}"#
        }
        let hooks: [String: MCPStdioServer.MethodHandler] = [
            "benchmark/state": { params, context in .object(["turn": params["turn"] ?? .null, "lane": .string(context.laneID)]) },
            "benchmark/prepareTurn": { _, _ in throw MCLError(code: .invalidRequest, message: "Missing id") },
            "ping": { _, _ in .string("unexpected") }
        ]
        let (frames, calls) = try await session([initialize, request(1, "benchmark/state"), initialized,
            request(2, "benchmark/state"), request(3, "benchmark/prepareTurn"), request(4, "custom/missing"), ping], methods: hooks)
        let replies = try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        func response(_ id: JSONValue) -> JSONValue? { replies.first { $0["id"] == id } }
        #expect(replies.count == 6 && calls.isEmpty)
        #expect(response(.int(1))?["error"]?["code"] == .int(-32600))
        #expect(response(.int(2))?["result"] == .object(["turn": .int(42), "lane": .string("lane")]))
        #expect(response(.int(3))?["error"]?["code"] == .int(-32602))
        #expect(response(.int(4))?["error"]?["code"] == .int(-32601))
        #expect(response(.string("ping"))?["result"] == .object([:]))
    }

    @Test func oversizedFrameIsDiscardedThroughDelimiter() async throws {
        let limit = MCPStdioServer.maxFrameBytes, log = SessionLog()
        let stream = AsyncStream<Data> { input in
            input.yield(Data(repeating: 32, count: limit)); input.yield(Data("over".utf8)); input.yield(Data((ping + "\n" + ping + "\n" + ping).utf8)); input.finish()
        }
        try await MCPStdioServer(context: .init(clientID: "test", laneID: "desktop", laneKind: .desktop)) { _, _, _ in .text("unexpected") }
            .run(input: stream) { await log.write($0) }
        let replies = try await log.frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.count == 3); #expect(replies[0]["error"]?["code"] == .int(-32600))
        #expect(replies[1]["id"] == .string("ping")); #expect(replies[2]["error"]?["code"] == .int(-32700))
    }

    @Test func cancellationIsConcurrentAndSuppressesResponse() async throws {
        let (input, feed) = AsyncStream<Data>.makeStream(), log = SessionLog()
        let server = MCPStdioServer(context: .init(clientID: "test", laneID: "desktop", laneKind: .desktop)) { _, _, _ in
            feed.yield(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#.utf8) + Data([10]))
            try? await Task.sleep(for: .seconds(3)); await log.called(Task.isCancelled ? "cancelled" : "expired")
            feed.finish(); return .text("late")
        }
        feed.yield(Data(([initialize, initialized, call, ping].joined(separator: "\n") + "\n").utf8))
        try await server.run(input: input) { await log.write($0) }
        #expect(await log.calls == ["cancelled"])
        let replies = try await log.frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(replies.map { $0["id"] } == [.int(0), .string("ping")])
    }
}
