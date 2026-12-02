import Foundation
import MCLContracts
import Testing

@Suite("lanesctl live scenario replay") struct ScenarioReplayTests {
    static let cases = ["desktop/01-notes-10step-226rows", "desktop/02-stale-ref-recovery", "desktop/03-strict-background-refusal",
        "desktop/04-large-ax-tree-1000nodes-find", "desktop/05-visual-crop-dedup", "browser/01-settings-10field-60checkboxes",
        "browser/02-large-dom-1000nodes-find", "browser/03-stale-ref-navigation", "browser/04-two-sessions-borrowed-tab-isolation",
        "browser/05-password-manager-oopif-immunity"]

    private func fixture(_ name: String) throws -> JSONValue {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: root.appendingPathComponent("bench/scenarios/\(name).json")))
    }

    private func run(_ document: JSONValue, _ calls: [(String, [String: JSONValue])]) throws -> [JSONValue] {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let encoder = JSONEncoder()
        func text(_ value: JSONValue) throws -> String { try String(decoding: encoder.encode(value), as: UTF8.self) }
        let inputOnly = document.objectValue!.filter { ["schema_version", "sessions", "lane", "events", "initial_state"].contains($0.key) }
        let file = try harness.file("scenario.json", text(.object(inputOnly)))
        var lines = [FixtureMCPTests.initialize]
        for (index, call) in calls.enumerated() {
            lines.append(try text(.object(["jsonrpc": .string("2.0"), "id": .int(Int64(index + 2)), "method": .string(call.0), "params": .object(call.1)])))
        }
        let run = try harness.run(["mcp", "--fixture", file.path], input: lines.joined(separator: "\n") + "\n")
        #expect(run.code == 0); #expect(run.err.isEmpty); let replies = try run.lines()
        try #require(replies.count == calls.count + 1); return Array(replies.dropFirst())
    }

    @Test(arguments: Self.cases) func independentOracle(_ name: String) throws {
        let document = try fixture(name), turns = try #require(document["v2"]?.arrayValue)
        var calls: [(String, [String: JSONValue])] = []
        for turn in turns {
            calls.append(("benchmark/prepareTurn", ["id": turn["id"]!, "session": turn["session"]!, "events": turn["before"] ?? .array([])]))
            calls.append(("tools/call", ["name": turn["tool"]!, "arguments": turn["arguments"]!]))
        }
        calls.append(("benchmark/state", [:])); let replies = try run(document, calls)
        var observed: [String: JSONValue] = [:]
        for (index, turn) in turns.enumerated() {
            #expect(replies[index * 2]["result"]?["ok"] == .bool(true))
            var result = try #require(replies[index * 2 + 1]["result"]?.objectValue)
            let blocks = try #require(result["content"]?.arrayValue)
            result["imageBlockCount"] = .int(Int64(blocks.filter { $0["type"] == .string("image") }.count))
            observed[turn["id"]!.stringValue!] = .object(result)
        }
        let state = try #require(replies.last?["result"]?["state"])
        let facts = JSONValue.object(["turns": .object(observed), "state": state])
        for condition in document["oracle"]!["shared"]!.arrayValue! + document["oracle"]!["v2"]!.arrayValue! {
            let path = try #require(condition["path"]?.stringValue)
            let actual = path.split(separator: "/").reduce(Optional(facts)) { parent, raw in
                let key = raw.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                return parent?[key] ?? Int(key).flatMap { index in parent?.arrayValue.flatMap { $0.indices.contains(index) ? $0[index] : nil } }
            }
            #expect(actual == condition["equals"], "\(name): \(path)")
        }
    }

    @Test func invalidAliasesAndMixedBatchLeaveBackingUntouched() throws {
        let document = try fixture(Self.cases[0]); let first = document["v2"]!.arrayValue![0]
        let prepare: (String, [String: JSONValue]) = ("benchmark/prepareTurn", ["id": .string("custom"), "session": first["session"]!, "events": .array([])])
        let set = JSONValue.object(["op": .string("set"), "ref": .string("body"), "value": .string("counterfactual edit")])
        func edit(_ steps: [JSONValue], extra: Bool = false) -> (String, [String: JSONValue]) {
            var args: [String: JSONValue] = ["lane": .string("fixture-desktop"), "at": .string("r1"), "steps": .array(steps)]
            if extra { args["foreground"] = .bool(true) }
            return ("tools/call", ["name": .string("act"), "arguments": .object(args)])
        }
        let since: (String, [String: JSONValue]) = ("tools/call", ["name": .string("observe"), "arguments": .object(["window": .string("notes-window"), "since": .string("r1")])])
        let replies = try run(document, [prepare, ("tools/call", ["name": first["tool"]!, "arguments": first["arguments"]!]),
            prepare, edit([set], extra: true), prepare, edit([set, .object(["op": .string("click"), "ref": .string("missing")])]),
            ("benchmark/state", [:]), prepare, edit([set]), ("benchmark/state", [:]), since])
        #expect(replies[3]["error"]?["code"] == .int(-32602))
        #expect(replies[5]["result"]?["structuredContent"]?["error"] == .string("stale_ref"))
        #expect(replies[6]["result"]?["state"] == document["initial_state"]?["backend"])
        let write = try #require(replies[8]["result"])
        #expect(write["structuredContent"]?["delta"]?["body"] == .string("counterfactual edit"))
        #expect(write["content"] == .array([]))
        #expect(replies[9]["result"]?["state"]?["notes"]?["note-17"]?["body"] == .string("counterfactual edit"))
        #expect(replies[9]["result"]?["state"]?["editCount"] == .int(1))
        let patch = try #require(replies[10]["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(patch.contains("~body")); #expect(patch.contains("counterfactual edit")); #expect(!patch.contains(" reset "))
    }

    @Test func exactSearchDoesNotEchoRowsButBroaderSearchStillIdentifiesMatches() throws {
        let document = try fixture("browser/02-large-dom-1000nodes-find")
        let turn = try #require(document["v2"]?.arrayValue?.first)
        let exact = try #require(turn["arguments"]?.objectValue)
        func find(_ args: [String: JSONValue]) -> (String, [String: JSONValue]) {
            ("tools/call", ["name": .string("browser_find"), "arguments": .object(args)])
        }
        var broad = exact; broad["text"] = .string("calib")
        var invalid = exact; invalid["cursor"] = .string("expired")
        let replies = try run(document, [find(exact), find(broad), find(invalid)])
        func text(_ index: Int) throws -> String { try #require(replies[index]["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue) }
        let matches = try #require(replies[0]["result"]?["structuredContent"]?["matches"]?.arrayValue)
        let ref = try #require(matches.first?["ref"]?.stringValue)
        let summary = try text(0)
        #expect(!summary.contains(ref)); #expect(!summary.contains("\n"))
        #expect(try text(1).contains("Fixture calibration"))
        #expect(try text(2).contains("cursor"))
    }

    @Test func unrootedDepthLimitDoesNotExposeGrandchildren() throws {
        var document = try #require(fixture("browser/05-password-manager-oopif-immunity").objectValue)
        var initial = try #require(document["initial_state"]?.objectValue), nodes = try #require(initial["nodes"]?.arrayValue)
        nodes.append(.object(["ref": .string("nested"), "role": .string("button"), "parentRef": .string("status"), "actions": .array([.string("click")])]))
        initial["nodes"] = .array(nodes); document["initial_state"] = .object(initial)
        let replies = try run(.object(document), [1, 2].map { depth in
            ("tools/call", ["name": .string("browser_snapshot"), "arguments": .object(["tab": .string("fixture-page"), "depth": .int(depth)])])
        })
        #expect(replies[0]["result"]?["structuredContent"]?["visibleRefs"] == .array([.string("nickname"), .string("save")]))
        #expect(replies[1]["result"]?["structuredContent"]?["visibleRefs"]?.arrayValue?.contains(.string("nested")) == true)
    }
}
