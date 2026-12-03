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
    @Test func notesCollapseToFourRecords() async throws {
        let engine: any SemanticProjectorProtocol = SemanticEngine()
        let view = await engine.project(snapshot: snapshot(notes()), clientID: "A", sinceReceipt: nil, budget: ProjectionBudget())
        #expect(view.compactText == """
            N1 r1
            e2 list Notes rows=1/226
             r17 row "Project note 17" selected
            e31 edit Body focused
            e42 btn Checklist
            """)
        #expect(CompactNotation.estimate(view.compactText) <= 48)
        try expectO200k(view.compactText, pieces: "N|1| r|1|\n|e|2| list| Notes| rows|=|1|/|226|\n| r|17| row| \"|Project| note| |17|\"| selected|\n|e|31| edit| Body| focused|\n|e|42| btn| Checklist", maximum: 38)
        #expect(view.nodes.map(\.ref) == ["e2", "r17", "e31", "e42"])
        #expect(view.complete && view.cursor == nil && view.omittedCount == 225)
    }

    @Test func settingsCollapseAndPreserveMixedSiblings() async throws {
        let engine = SemanticEngine()
        let nodes = [SemanticNode(ref: "main", role: "main", label: "Preferences"),
                     SemanticNode(ref: "title", parentRef: "main", role: "heading", label: "Account settings")] +
            (1...60).map { SemanticNode(ref: "c\($0)", parentRef: "main", role: "checkbox", label: "Notification option \($0)") } +
            [SemanticNode(ref: "name", parentRef: "main", role: "textbox", label: "Display name"),
             SemanticNode(ref: "save", parentRef: "main", role: "button", label: "Save")]
        let view = await engine.project(snapshot: snapshot(nodes), clientID: "A")
        #expect(view.nodes.map(\.ref) == ["main", "title", "name", "save"])
        #expect(view.compactText.contains("items=0/60"))
        #expect(view.compactText.contains("edit \"Display name\""))
        #expect(view.compactText.contains("btn Save"))
        try expectO200k(view.compactText, pieces: "N|1| r|1|\n|main| main| Preferences| items|=|0|/|60|\n| title| h| \"|Account| settings|\"\n| name| edit| \"|Display| name|\"\n| save| btn| Save", maximum: 29)
        let partial = await engine.project(snapshot: snapshot(nodes, complete: false), clientID: "A")
        #expect(!partial.complete && partial.compactText.hasPrefix("N1 r1 partial"))
        #expect(partial.compactText.contains("seen=60 total=? shown=0"))
        #expect(!partial.compactText.contains("items=60"))
    }

    @Test func compactFieldsCannotImpersonateLabelsFlagsOrSentinels() async {
        let nodes = [SemanticNode(ref: "nil", role: "edit"), .init(ref: "blank", role: "edit", value: ""),
                     .init(ref: "empty", role: "edit", label: "empty", value: "empty"),
                     .init(ref: "null", role: "edit", label: "null", value: "null"),
                     .init(ref: "flag", role: "checkbox", label: "checked", checked: false),
                     .init(ref: "!x", role: "btn", label: "=X", value: "<redacted>", actions: ["a,b", "!fill"]),
                     .init(ref: "~x", role: "txt", label: "in=parent", value: "\"\n+ref\u{202e}")]
        let result = await SemanticEngine().project(snapshot: snapshot(nodes), clientID: "A")
        #expect(result.compactText == #"""
            N1 r1
            nil edit
            blank edit empty
            empty edit "empty" =empty
            "null" edit "null" ="null"
            flag chk "checked" unchecked
            "!x" btn "=X" ="<redacted>" !"!fill","a,b"
            "~x" txt "in=parent" ="\"\n+ref\u{202e}"
            """#)
    }

    @Test func desktopDisplayProjectionStripsOnlySyntheticNoise() async {
        let button = SemanticNode(ref: "e1", role: "AXButton", identifier: "_NS:42",
                                  actions: ["AXPress", "AXShowMenu"])
        let window = SemanticNode(ref: "e2", role: "AXWindow", subrole: "AXStandardWindow", identifier: "searchField",
                                  actions: ["AXRaise", "AXZoomWindow"])
        let row = SemanticNode(ref: "e3", role: "AXRow", subrole: "AXTableRow", identifier: "550e8400-e29b-41d4-a716-446655440000")
        let scroll = SemanticNode(ref: "e4", role: "AXScrollArea", actions: [
            "AXScrollDownByPage", "AXScrollLeftByPage", "AXShowMenu"
        ])
        let fields = CompactNotation.fields(button, more: false, desktop: true)
        #expect(fields["id"] == nil && fields["kind"] == nil && fields["actions"] == "AXShowMenu")
        let windowFields = CompactNotation.fields(window, more: false, desktop: true)
        #expect(windowFields["id"] == "searchField" && windowFields["kind"] == nil && windowFields["actions"] == "AXZoomWindow")
        let rowFields = CompactNotation.fields(row, more: false, desktop: true)
        #expect(rowFields["id"] == nil && rowFields["kind"] == nil)
        #expect(CompactNotation.fields(scroll, more: false, desktop: true)["actions"] == "AXShowMenu")

        let engine = SemanticEngine()
        var source = snapshot([button, window, row, scroll])
        let browser = await engine.project(snapshot: source, clientID: "A")
        #expect(browser.compactText.contains("_NS:42") && browser.compactText.contains("AXPress"))
        source.desktopPresentation = true
        let view = await engine.project(snapshot: source, clientID: "A")
        #expect(!view.compactText.contains("_NS:42") && !view.compactText.contains("AXPress"))
        #expect(view.nodes.first(where: { $0.ref == "e1" })?.identifier == "_NS:42")
        #expect(view.nodes.first(where: { $0.ref == "e1" })?.actions == ["AXPress", "AXShowMenu"])
    }

    @Test func rootRegionKeepsShownDenominatorAndUnknownTotalsWithinBudget() async {
        let nodes = (1...24).map { SemanticNode(ref: "r\($0)", role: "row", selected: $0 <= 10) }
        let engine = SemanticEngine(), full = await engine.project(snapshot: snapshot(nodes), clientID: "A")
        #expect(full.compactText.hasPrefix("N1 r1 rows=10/24\n"))
        let partial = await engine.project(snapshot: snapshot(nodes, complete: false), clientID: "A")
        #expect(partial.compactText.contains("seen=24 total=? shown=10"))
        for cap in 52...63 {
            let view = await engine.project(snapshot: snapshot(nodes), clientID: "A", budget: .init(maxEstimatedTokens: cap))
            #expect(CompactNotation.estimate(view.compactText) <= cap)
            #expect(view.compactText.contains("rows=\(view.nodes.count)/24"))
        }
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
        #expect(view.compactText.contains("\n static txt =\"Read me\"\n tail h"))
    }

    @Test func collapsedRowsWithCriticalDescendantsSurvive() async {
        var nodes = notes()
        nodes.append(SemanticNode(ref: "err", parentRef: "r200", role: "AXAlert", label: "Conflict"))
        nodes.append(SemanticNode(ref: "modal", parentRef: "r198", role: "dialog", label: "Confirm"))
        nodes.append(SemanticNode(ref: "explain", parentRef: "modal", role: "AXStaticText", value: "Review the change"))
        let view = await SemanticEngine().project(snapshot: snapshot(nodes), clientID: "A")
        #expect(view.compactText.contains("rows=3/226"))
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
        #expect(view.compactText.contains("=<redacted>"))
        #expect(view.compactText.contains("=\"abc…\" more=text"))
        #expect(!String(decoding: try JSONEncoder().encode(view), as: UTF8.self).contains(secret))
        let hidden = await engine.find(snapshot: snapshot(nodes), query: .init(text: secret))
        #expect(hidden.matches.isEmpty)
        let found = await engine.find(snapshot: snapshot(nodes), query: .init(text: "password"))
        #expect(found.matches.first?.node.value == "<redacted>")
        #expect(!String(decoding: try JSONEncoder().encode(found), as: UTF8.self).contains(secret))
    }
}
