import Foundation
import MCLBrowserEngine
import MCLContracts
import Testing

@Suite struct BrowserResponseBudgetTests {
    @Test func responseByteBudgets() async throws {
        let outline = (1...10).map { "textbox Field \($0) — résumé \"billing\"" }.joined(separator: "\n")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fixture = BrowserFixture(snapshotText: outline, reader: .init(profiles: [.init(name: "Fixture", directory: directory)]))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func check(_ tool: String, _ response: MCPCallResult, _ ceiling: Int) throws {
            let bytes = try encoder.encode(response)
            #expect(!response.isError)
            #expect(bytes.count <= ceiling, "\(tool): \(bytes.count) bytes exceeds \(ceiling)")
        }
        try check("tabs", await fixture.call("browser_tabs"), 352)
        let snapshot = await fixture.call("browser_snapshot")
        #expect(snapshot.structuredContent?["text"] == .string(outline))
        try check("snapshot", snapshot, 672)
        let find = await fixture.call("browser_find", ["role": .string("textbox")])
        try check("find", find, 1088)
        let matches = try #require(find.structuredContent?["matches"]?.arrayValue)
        let fields: [JSONValue] = try matches.map { match in
            .object(["ref": try #require(match["ref"]), "value": .string("fixture input")])
        }
        #expect(fields.count == 8)
        try check("fill_form", await fixture.call("browser_act", ["action": .string("fill_form"), "fields": .array(fields)]), 312)
        try check("evaluate", await fixture.call("browser_evaluate", ["expression": .string("6*7")]), 96)
        _ = await fixture.call("browser_screenshot")
        try check("screenshot_dedup", await fixture.call("browser_screenshot"), 170)
        try check("navigate", await fixture.call("browser_navigate", ["action": .string("reload")]), 112)
        try check("close", await fixture.call("browser_close"), 152)
        try check("auth_status", await fixture.call("chrome_profile_auth_status", ["site": .string("example.test")]), 352)
    }
}
