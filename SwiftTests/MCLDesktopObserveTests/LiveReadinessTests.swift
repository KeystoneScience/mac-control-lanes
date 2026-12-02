import CoreGraphics
import Foundation
import MCLContracts
import Testing
@testable import MCLDesktopObserve

extension MCLDesktopObserveTests {
    private func notesRows() -> [Int: TreeRow] {
        var rows = Dictionary(uniqueKeysWithValues: (100...190).map { ($0, TreeRow(role: "AXRow")) })
        rows[0] = TreeRow(role: "AXWindow", children: [90, 1])
        rows[90] = TreeRow(role: "AXTable", children: Array(100...190))
        for depth in 1..<12 {
            rows[depth] = TreeRow(role: ["AXSplitGroup", "AXScrollArea", "AXGroup"][depth % 3], children: [depth + 1])
        }
        rows[12] = TreeRow(role: "AXTextArea", value: "body")
        return rows
    }

    @Test func depthTwelveEditorWinsOverCrowdedSidebarWithOrWithoutFocusHint() throws {
        for focus: Int? in [12, nil] {
            let tree = FixtureTree(notesRows(), focus: focus), snapshot = tree.scan()
            let editor = try #require(snapshot.nodes.first { $0.role == "AXTextArea" })
            #expect(editor.focused == (focus != nil) && editor.value == "body")
            #expect(editor.parentRef == "r11" && snapshot.nodes.count == 64 && !snapshot.complete)
            #expect(snapshot.truncatedBy == "max_returned")
            #expect(tree.detailReads.withLock { Array($0.prefix(13)) } == Array(0...12))
        }
    }

    @Test func focusHintCannotEscapeRootBypassProtectedAncestorsOrIgnoreBudgets() {
        var rows = notesRows()
        rows[3] = TreeRow(role: "AXSheet", title: "Authorization", children: [4])
        let protected = FixtureTree(rows, focus: 12)
        #expect(!protected.scan().nodes.contains { $0.ref == "r12" })
        #expect(!protected.detailReads.withLock { $0.contains(3) || $0.contains(12) })
        rows[999] = TreeRow(role: "AXTextArea", value: "another window")
        let foreign = FixtureTree(rows, focus: 999)
        #expect(!foreign.scan().nodes.contains { $0.ref == "r999" })
        let reparented = FixtureTree(rows, focus: 999, parentHints: [999: 0])
        #expect(!reparented.scan().nodes.contains { $0.ref == "r999" })
        #expect(!reparented.detailReads.withLock { $0.contains(999) })
        let limited = FixtureTree(notesRows(), focus: 12).scan(AXScanner(maxVisited: 4))
        #expect(!limited.complete && limited.truncatedBy == "max_visited" && limited.nodes.count <= 4)
        let expired = FixtureTree(notesRows(), focus: 12).scan(expired: { true })
        #expect(expired.nodes.isEmpty && expired.truncatedBy == "deadline")
    }

    @Test func progressiveSizingUsesRetinaWindowLocalROIRegardlessOfScreenOrigin() throws {
        let frame = try makeFrame(width: 1920, height: 1440)
        let bounds = RectValue(x: -1600, y: -340, width: 960, height: 720), capturer = WindowCapturer()
        let overview = try capturer.encode(frame, bounds: bounds, crop: nil, maxEdge: nil)
        #expect(overview.width == 640 && overview.height == 480 && overview.cropOrigin == nil)
        let explicit = try capturer.encode(frame, bounds: bounds, crop: nil, maxEdge: 1600)
        #expect(explicit.width == 1600 && explicit.height == 1200)
        let roi = RectValue(x: 800.25, y: 600.25, width: 64.5, height: 48.5)
        let crisp = try capturer.encode(frame, bounds: bounds, crop: roi, maxEdge: nil)
        #expect(crisp.width == 128 && crisp.height == 96 && crisp.scale == 2)
        #expect(crisp.cropOrigin == RectValue(x: 800.5, y: 600.5, width: 64, height: 48))
        let large = try capturer.encode(frame, bounds: bounds, crop: RectValue(x: 10, y: 10, width: 800, height: 300), maxEdge: nil)
        #expect(large.width == 1280 && large.height == 480)
    }

    @Test func tileDeltaKeepsSingleChannelUnitAndUsesTightTopLeftRetinaBounds() throws {
        let bounds = RectValue(x: -900, y: -400, width: 35.5, height: 33.5)
        let original = try makeFrame(width: 71, height: 67)
        func compare(_ points: [CGPoint]) throws -> WindowFrameDelta {
            WindowFrameDelta.compare(from: original, to: try makeFrame(width: 71, height: 67, changedPixels: points), bounds: bounds)
        }
        guard case .unchanged = try compare([]) else { Issue.record("Equal frames differ"); return }
        for (points, box) in [([CGPoint(x: 70, y: 66)], CGRect(x: 70, y: 66, width: 1, height: 1)),
                              ([CGPoint(x: 31, y: 30), CGPoint(x: 33, y: 34)], CGRect(x: 31, y: 30, width: 3, height: 5))] {
            guard case .region(let logical, let pixels, let image) = try compare(points) else { Issue.record("Missing dirty patch"); return }
            #expect(pixels == box && image.width == Int(box.width) && image.height == Int(box.height))
            #expect(logical == RectValue(x: box.minX / 2, y: box.minY / 2, width: box.width / 2, height: box.height / 2))
        }
        guard case .full = try compare([.zero, CGPoint(x: 70, y: 66)]) else { Issue.record("Distant changes require a full frame"); return }
        let otherSize = try makeFrame(width: 70, height: 67)
        guard case .full = WindowFrameDelta.compare(from: original, to: otherSize, bounds: bounds) else { Issue.record("Dimensions changed"); return }
    }

    @Test func timeoutShrinksToTheRemainingBudgetAndNeverResetsToTheSystemDefault() throws {
        #expect(try AXQuery.timeout(remaining: .seconds(5)) == 0.25)
        #expect(try AXQuery.timeout(remaining: .milliseconds(17)) == 0.017)
        #expect(throws: AXReadFailure.self) { try AXQuery.timeout(remaining: .zero) }
        #expect(throws: AXReadFailure.self) { try AXQuery.timeout(remaining: .milliseconds(-2)) }
    }

    @Test func shelfAndOffscreenWindowsNeverReachCapture() async throws {
        let backend = FixtureBackend(), service = backend.service(), row = fixtureWindow()
        for (minimized, onScreen, shelved) in [(false, false, false), (true, true, false), (false, true, true)] {
            backend.state.withLock { $0.rows = [WindowDescriptor(handle: "", windowID: row.windowID, process: row.process, title: row.title,
                bounds: row.bounds, isMinimized: minimized, isOnScreen: onScreen, isShelved: shelved, documentID: row.documentID)] }
            let window = try #require(try await service.listWindows(appBundleID: nil).first)
            let result = try await service.observeWindow(windowHandle: window.handle, includeImage: true, context: fixtureContext)
            #expect(result.structuredContent?["imageOmission"] == .string("window_offstage"))
        }
        #expect(backend.state.withLock { $0.captureCalls == 0 })
        let display = CGRect(x: -1440, y: -200, width: 1440, height: 900)
        #expect(NativeWindows.shelf(stage: true, layer: 0, bounds: CGRect(x: -1432, y: -175, width: 105, height: 75),
            displays: [display], subrole: "AXStandardWindow", logicalSize: CGSize(width: 800, height: 600), minimized: false))
    }

    @Test func dirtyAreaThresholdIsInclusiveAtThirtyFivePercent() throws {
        let bounds = RectValue(x: 0, y: 0, width: 20, height: 20), original = try makeFrame(width: 20, height: 20)
        func delta(_ lastRow: Int) throws -> WindowFrameDelta {
            WindowFrameDelta.compare(from: original,
                to: try makeFrame(width: 20, height: 20, changedPixels: [.zero, CGPoint(x: 9, y: lastRow)]), bounds: bounds)
        }
        guard case .region(_, let box, _) = try delta(13) else { Issue.record("35% must still produce an ROI"); return }
        #expect(box == CGRect(x: 0, y: 0, width: 10, height: 14))
        guard case .full = try delta(14) else { Issue.record("More than 35% must use the full frame"); return }
    }

    @Test func timestampArithmeticAndSessionFlagsDoNotNeedARealSession() {
        #expect(NativeWindows.startMicros(timeval(tv_sec: 9_007_199_254, tv_usec: 740_993)) == 9_007_199_254_740_993)
        #expect(NativeWindows.startMicros(timeval(tv_sec: Int.max, tv_usec: 0)) == nil)
        #expect(NativeWindows.startMicros(timeval(tv_sec: 1, tv_usec: 1_000_000)) == nil)
        var flags: [String: Any] = [kCGSessionOnConsoleKey as String: true, kCGSessionLoginDoneKey as String: true]
        func state(_ values: [String: Any]) -> GUISessionState {
            let evidence = SessionOracle.evidence(from: values)
            return SessionOracle { evidence }.currentState()
        }
        #expect(state(flags) == .active)
        flags["CGSSessionScreenIsLocked"] = true
        #expect(state(flags) == .locked)
        flags["CGSSessionScreenIsLocked"] = "0"
        #expect(state(flags) == .unknown)
        flags["CGSSessionScreenIsLocked"] = false
        flags[kCGSessionOnConsoleKey as String] = false
        #expect(state(flags) == .inactive)
        flags[kCGSessionOnConsoleKey as String] = 2
        #expect(state(flags) == .unknown)
    }
}
