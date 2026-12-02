import Foundation
import MCLContracts
import MCLSemantics
import Testing

private let tokenizerPython = ProcessInfo.processInfo.environment["MCL_TIKTOKEN_PYTHON"]

private func benchmarkPython(_ code: String, _ arguments: [String]) throws -> Data {
    let process = Process(), output = Pipe()
    process.executableURL = URL(fileURLWithPath: try #require(tokenizerPython))
    process.arguments = ["-B", "-c", code] + arguments
    process.standardOutput = output
    try process.run()
    let bytes = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
    return bytes
}

private func measuredPieces(_ text: String) throws -> [String] {
    let bytes = try benchmarkPython("""
        import json, sys, tiktoken
        assert tiktoken.__version__ == '0.12.0'
        encoding = tiktoken.get_encoding('o200k_base')
        print(json.dumps([encoding.decode([token]) for token in encoding.encode_ordinary(sys.argv[1])]))
        """, [text])
    return try JSONDecoder().decode([String].self, from: bytes)
}

func expectO200k(_ text: String, pieces: String, maximum: Int, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let golden = pieces.components(separatedBy: "|")
    #expect(text.utf8.elementsEqual(golden.joined().utf8), sourceLocation: sourceLocation)
    #expect(golden.count <= maximum, sourceLocation: sourceLocation)
    if tokenizerPython != nil { #expect(try measuredPieces(text) == golden, sourceLocation: sourceLocation) }
}

@Suite(.enabled(if: tokenizerPython != nil, "Set MCL_TIKTOKEN_PYTHON to Python with bench/runner/requirements.txt installed"))
struct BenchmarkNotationTests {
    private func checkBudget(_ name: String, _ text: String, maximum: Int, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let count = try measuredPieces(text).count
        print("\(name): \(count) o200k_base tokens")
        #expect(count <= maximum, sourceLocation: sourceLocation)
    }

    private func scenario(_ name: String, windowContents: Bool = false) throws -> SemanticSnapshot {
        let bench = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("bench")
        let bytes = try benchmarkPython("""
            import json, sys
            from pathlib import Path
            bench, name, contents = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
            sys.path.insert(0, str(bench / 'runner'))
            from scenario_format import expand_nodes
            fixture = json.loads((bench / 'scenarios' / (name + '.json')).read_text())
            state, session = fixture['initial_state'], fixture['sessions']['agent-a']
            defaults = dict(focused=False, selected=False, enabled=True, visible=True, secure=False, actions=[])
            nodes = [dict(defaults, **node) for node in expand_nodes(state['nodes'])]
            if contents == 'true':
                assert nodes[0]['ref'] == state['target'] and nodes[0]['role'] == 'AXWindow'
                nodes = nodes[1:]
                for node in nodes:
                    if node.get('parentRef') == state['target']: del node['parentRef']
            print(json.dumps(dict(laneAlias=session['laneID'], generation=session['generation'],
                  targetHandle=state['target'], revision=state['revision'], complete=True, nodes=nodes)))
            """, [bench.path, name, String(windowContents)])
        return try JSONDecoder().decode(SemanticSnapshot.self, from: bytes)
    }

    @Test func fullReplayFixturesPreserveFieldsWithinTheirBudgets() async throws {
        let engine = SemanticEngine()
        let notes = try scenario("desktop/01-notes-10step-226rows", windowContents: true)
        let settings = try scenario("browser/01-settings-10field-60checkboxes")
        let page = await engine.project(snapshot: notes, clientID: "A")
        let form = await engine.project(snapshot: settings, clientID: "A")
        #expect(page.complete && page.omittedCount == 225 && page.nodes.count == 4)
        #expect(page.nodes.first { $0.ref == "body" }?.value == "Project note 17\nSeed entry.")
        #expect(form.complete && form.omittedCount == 60 && form.nodes.filter { $0.value == "" }.count == 10)
        try checkBudget("Notes replay outline", page.compactText, maximum: 50)
        try checkBudget("Settings replay outline", form.compactText, maximum: 129)
    }

    @Test func largeReplayFindsRetainRankedHitsAndAncestors() async throws {
        let engine = SemanticEngine()
        let desktop = try scenario("desktop/04-large-ax-tree-1000nodes-find")
        let browser = try scenario("browser/02-large-dom-1000nodes-find")
        let rows = await engine.find(snapshot: desktop, query: .init(text: "Calibration target", role: "AXRow", withinRef: "active"))
        let buttons = await engine.find(snapshot: browser, query: .init(text: "Fixture calibration", role: "button", withinRef: "current"))
        #expect(rows.totalKnown == 7 && rows.cursor != nil && rows.matches.map(\.node.ref) == ["row-17", "row-129", "row-283", "row-411", "row-507"])
        #expect(buttons.totalKnown == 3 && buttons.matches.map(\.node.ref) == ["item-22", "item-404", "item-777"])
        #expect(rows.matches.allSatisfy { $0.ancestorContext == "alpha group Alpha" })
        #expect(buttons.matches.allSatisfy { $0.ancestorContext == "current region \"Current items\"" })
        try checkBudget("Desktop replay find", rows.compactText, maximum: 72)
        try checkBudget("Browser replay find", buttons.compactText, maximum: 48)
    }
}
