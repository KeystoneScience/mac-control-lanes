import Foundation
import MCLContracts
@testable import MCLSemantics
import Testing

func snapshot(_ nodes: [SemanticNode], _ revision: String = "r1", generation: UInt64 = 1,
              target: String = "notes", complete: Bool = true, truncated: String? = nil) -> SemanticSnapshot {
    SemanticSnapshot(laneAlias: "N1", targetHandle: target, revision: revision, generation: generation,
                     complete: complete, truncatedBy: truncated, nodes: nodes)
}

func notes() -> [SemanticNode] {
    [SemanticNode(ref: "wrap", role: "AXSplitGroup"),
     SemanticNode(ref: "e2", parentRef: "wrap", role: "AXOutline", label: "Notes")] + (1...226).map { index in
        SemanticNode(ref: "r\(index)", parentRef: "e2", role: "AXRow", label: "Project note \(index)", selected: index == 17)
    } + [SemanticNode(ref: "wrap2", parentRef: "wrap", role: "AXGroup"),
         SemanticNode(ref: "e31", parentRef: "wrap2", role: "AXTextArea", label: "Body", focused: true),
         SemanticNode(ref: "e42", parentRef: "wrap2", role: "AXButton", label: "Checklist")]
}

@Suite struct ProjectionTests {
    @Test func notesCollapseToFourRecords() async {
        let engine: any SemanticProjectorProtocol = SemanticEngine()
        let view = await engine.project(snapshot: snapshot(notes()), clientID: "A", sinceReceipt: nil, budget: ProjectionBudget())
        #expect(view.compactText == """
            N1 r1 full
            e2 list "Notes" rows=226 shown=1
             r17 row "Project note 17" selected
            e31 edit "Body" focused
            e42 btn "Checklist"
            """)
        #expect(CompactNotation.estimate(view.compactText) <= 48)
        #expect(view.nodes.map(\.ref) == ["e2", "r17", "e31", "e42"])
        #expect(view.complete && view.cursor == nil && view.omittedCount == 225)
    }

    @Test func settingsCollapseAndPreserveMixedSiblings() async {
        let engine = SemanticEngine()
        let nodes = [SemanticNode(ref: "main", role: "main", label: "Preferences"),
                     SemanticNode(ref: "title", parentRef: "main", role: "heading", label: "Account settings")] +
            (1...60).map { SemanticNode(ref: "c\($0)", parentRef: "main", role: "checkbox", label: "Notification option \($0)") } +
            [SemanticNode(ref: "name", parentRef: "main", role: "textbox", label: "Display name"),
             SemanticNode(ref: "save", parentRef: "main", role: "button", label: "Save")]
        let view = await engine.project(snapshot: snapshot(nodes), clientID: "A")
        #expect(view.nodes.map(\.ref) == ["main", "title", "name", "save"])
        #expect(view.compactText.contains("items=60 shown=0"))
        #expect(view.compactText.contains("edit \"Display name\""))
        #expect(view.compactText.contains("btn \"Save\""))
        let partial = await engine.project(snapshot: snapshot(nodes, complete: false), clientID: "A")
        #expect(!partial.complete && partial.compactText.hasPrefix("N1 r1 partial"))
        #expect(partial.compactText.contains("seen=60 total=? shown=0"))
        #expect(!partial.compactText.contains("items=60"))
    }

    @Test func prunesOnlyEmptyWrappersAndPreservesReadingOrder() async {
        let nodes = [SemanticNode(ref: "root", role: "AXGroup", label: "Panel"),
                     SemanticNode(ref: "empty", parentRef: "root", role: "presentation"),
                     SemanticNode(ref: "inner", parentRef: "empty", role: "div"),
                     SemanticNode(ref: "static", parentRef: "inner", role: "AXStaticText", value: "Read me"),
                     SemanticNode(ref: "tail", parentRef: "root", role: "AXHeading", label: "Next"),
                     SemanticNode(ref: "named", role: "AXGroup", subrole: "AXDialog"),
                     SemanticNode(ref: "scroll", role: "generic", actions: ["scroll"]),
                     SemanticNode(ref: "selected", role: "div", selected: true),
                     SemanticNode(ref: "focus", role: "presentation", focused: true),
                     SemanticNode(ref: "error", role: "AXSplitGroup", extraState: ["error": "Required"]),
                     SemanticNode(ref: "boundary", role: "AXGroup", extraState: ["landmark": "main"])]
        let view = await SemanticEngine().project(snapshot: snapshot(nodes), clientID: "A")
        #expect(view.nodes.map(\.ref) == ["root", "static", "tail", "named", "scroll", "selected", "focus", "error", "boundary"])
        #expect(view.nodes[1].parentRef == "root")
        #expect(view.compactText.contains("\n static txt value=\"Read me\"\n tail h"))
    }

    @Test func collapsedRowsWithCriticalDescendantsSurvive() async {
        var nodes = notes()
        nodes.append(SemanticNode(ref: "err", parentRef: "r200", role: "AXAlert", label: "Conflict"))
        nodes.append(SemanticNode(ref: "modal", parentRef: "r198", role: "dialog", label: "Confirm"))
        nodes.append(SemanticNode(ref: "explain", parentRef: "modal", role: "AXStaticText", value: "Review the change"))
        let view = await SemanticEngine().project(snapshot: snapshot(nodes), clientID: "A")
        #expect(view.compactText.contains("rows=226 shown=3"))
        #expect(["err", "modal", "explain", "r17", "e31", "e42"].allSatisfy(Set(view.nodes.map(\.ref)).contains))
    }

    @Test func limitsReserveCriticalControlsAndNeverOverspend() async {
        let nodes = (0..<28).map { SemanticNode(ref: "b\($0)", role: "button", label: "Action \($0)") } +
            [SemanticNode(ref: "s", role: "row", selected: true), SemanticNode(ref: "e", role: "textbox", focused: true),
             SemanticNode(ref: "m", role: "alert", label: "Problem")]
        let engine = SemanticEngine()
        for cap in [0, 1, 4, 11, 32, 70] {
            let view = await engine.project(snapshot: snapshot(nodes), clientID: "A", budget: .init(maxEstimatedTokens: cap))
            #expect(CompactNotation.estimate(view.compactText) <= cap)
            #expect(!view.complete && view.cursor != nil)
            if cap >= 32 { #expect(Set(["m", "e", "s"]).isSubset(of: Set(view.nodes.map(\.ref)))) }
        }
        let capped = await engine.project(snapshot: snapshot(nodes), clientID: "A", budget: .init(maxRecords: 3))
        #expect(capped.nodes.map(\.ref) == ["s", "e", "m"])
        let modalOnly = await engine.project(snapshot: snapshot(nodes), clientID: "A", budget: .init(maxRecords: 1))
        #expect(modalOnly.nodes.map(\.ref) == ["m"])
    }

    @Test func selectedRowNeighborsTakePriorityOnAShortList() async {
        let rows = (1...7).map { SemanticNode(ref: "r\($0)", role: "row", selected: $0 == 5) }
        let view = await SemanticEngine().project(snapshot: snapshot(rows), clientID: "A", budget: .init(maxRecords: 3))
        #expect(view.nodes.map(\.ref) == ["r4", "r5", "r6"])
    }

    @Test func secureValuesAreNeitherStoredNorSearchableAndUITextCannotInjectLines() async throws {
        let engine = SemanticEngine(), secret = "hidden-credential"
        let nodes = [SemanticNode(ref: "s", role: "AXTextField", label: "Password", value: secret, secure: true,
                                  extraState: ["text": secret]),
                     SemanticNode(ref: "t", role: "AXStaticText", label: "+\"Fake\"\\\n-e9\r~e8\t\u{202E}\u{2066}\u{85}", value: "abcdef"),
                     SemanticNode(ref: "n", role: "button", label: "-delete"), SemanticNode(ref: "u", role: "button", label: "~update")]
        let view = await engine.project(snapshot: snapshot(nodes), clientID: "A", budget: .init(maxValueExcerptChars: 3))
        #expect(view.compactText.split(separator: "\n").count == 5)
        #expect(view.compactText.contains(#""+\"Fake\"\\\n-e9\r~e8\t\u{202e}\u{2066}\u{85}""#))
        #expect(view.compactText.contains(#"btn "-delete""#) && view.compactText.contains(#"btn "~update""#))
        #expect(view.compactText.contains("value=<redacted>"))
        #expect(view.compactText.contains("value=\"abc…\" more=text"))
        #expect(!String(decoding: try JSONEncoder().encode(view), as: UTF8.self).contains(secret))
        let hidden = await engine.find(snapshot: snapshot(nodes), query: .init(text: secret))
        #expect(hidden.matches.isEmpty)
        let found = await engine.find(snapshot: snapshot(nodes), query: .init(text: "password"))
        #expect(found.matches.first?.node.value == "<redacted>")
        #expect(!String(decoding: try JSONEncoder().encode(found), as: UTF8.self).contains(secret))
    }
}
