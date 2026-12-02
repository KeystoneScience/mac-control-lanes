import Foundation
import MCLContracts
import Testing
@testable import MCLBrowserEngine

@Suite struct ChromeAXWireTests {
    private let tab = BrowserBackendTab(id: "tab", provenance: .created, url: "https://example.test/", documentGeneration: 7)
    private let wire = #"""
    {"nodes":[
      {"nodeId":"15","ignored":false,"role":{"type":"role","value":"slider"},"name":{"type":"computedString","value":"Volume"},"value":{"type":"number","value":0.75},"parentId":"12","backendDOMNodeId":15},
      {"nodeId":"10","ignored":false,"frameId":"frame","role":{"type":"internalRole","value":"RootWebArea"},"childIds":["11"]},
      {"nodeId":"11","ignored":true,"role":{"type":"role","value":"none"},"ignoredReasons":[{"name":"uninteresting","value":{"type":"boolean","value":true}}],"childIds":["12"]},
      {"nodeId":"12","ignored":true,"role":{"type":"role","value":"none"},"parentId":"11","childIds":["14","15","13"]},
      {"nodeId":"13","ignored":false,"role":{"type":"role","value":"checkbox"},"name":{"type":"computedString","value":"All"},"properties":[{"name":"checked","value":{"type":"tristate","value":"mixed"}}],"backendDOMNodeId":13},
      {"nodeId":"14","ignored":false,"role":{"type":"role","value":"textbox"},"name":{"type":"computedString","value":"Name"},"value":{"type":"string","value":"Ada"},"properties":[{"name":"focused","value":{"type":"booleanOrUndefined","value":true}},{"name":"selected","value":{"type":"booleanOrUndefined","value":true}},{"name":"disabled","value":{"type":"boolean","value":true}},{"name":"editable","value":{"type":"token","value":"plaintext"}},{"name":"readonly","value":{"type":"boolean","value":false}},{"name":"required","value":{"type":"boolean","value":true}}],"backendDOMNodeId":14}
    ]}
    """#
    private func convert(_ rows: [Fields], _ state: inout TabViewState) throws -> SemanticSnapshot {
        try BrowserAccessibility.convert(tree: .init(documentGeneration: 7, frames: [.init(id: "frame", documentGeneration: 7, url: tab.url, nodes: rows)]), tab: tab, lane: "test", state: &state)
    }

    @Test func chrome158WireReparentsInChildIDOrderAndPreservesTypedProperties() throws {
        let rows = try JSONDecoder().decode([String: [Fields]].self, from: Data(wire.utf8))["nodes"]!
        var state = TabViewState(generation: 7)
        let snapshot = try convert(rows, &state), nodes = snapshot.nodes
        #expect(snapshot.complete && nodes.map(\.role) == ["RootWebArea", "textbox", "slider", "checkbox"])
        #expect(nodes.dropFirst().allSatisfy { $0.parentRef == nodes[0].ref })
        #expect(nodes[1].focused && nodes[1].selected && !nodes[1].enabled && nodes[1].value == "Ada")
        #expect(nodes[1].extraState == ["editable": "plaintext", "required": "true", "readonly": "false"])
        #expect(nodes[2].value == "0.75" && nodes[3].checked == nil && nodes[3].extraState == ["checked": "mixed"])
        #expect(state.bindings[nodes[1].ref]?.backendDOMNodeID == 14 && state.bindings.count == 3)
        #expect(try convert(rows.reversed(), &state).revision == snapshot.revision)
    }

    @Test func incompleteEdgesCyclesConflictsAndSharedDOM() throws {
        var state = TabViewState(generation: 7)
        let root: Fields = ["nodeId": .string("root"), "childIds": .array([.string("absent")])]
        #expect(try !convert([root], &state).complete)
        let hidden: Fields = ["nodeId": .string("hidden"), "ignored": .bool(true), "childIds": .array([.string("hidden")])]
        #expect(throws: MCLError.self) { try convert([hidden], &state) }
        #expect(throws: MCLError.self) { try convert([root, ["nodeId": .string("absent"), "parentId": .string("other")]], &state) }
        let twins: [Fields] = ["static", "inline"].map { ["nodeId": .string($0), "backendDOMNodeId": .int(99)] }
        #expect(try convert(twins, &state).nodes.count == 2 && state.bindings.isEmpty)
    }
}
