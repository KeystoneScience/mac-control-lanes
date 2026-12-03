import AppKit
import ApplicationServices
import Foundation
import MCLContracts
import MCLRouting
import MCLSemantics
import Testing
@testable import MCLDesktopInput
@testable import MCLDesktopObserve
@testable import MacControlLanesApp

@Suite("Agent cursor overlay")
struct AgentCursorOverlayTests {
    @MainActor
    @Test func assignsDistinctSlotsAndReusesRetiredSlots() {
        let manager = makeManager()
        let first = context("first", generation: 1)
        let second = context("second", generation: 1)
        let third = context("third", generation: 1)

        manager.display(.init(context: first, action: .click, point: CGPoint(x: 10, y: 20)))
        manager.display(.init(context: second, action: .typing, point: CGPoint(x: 30, y: 40)))
        #expect(manager.slot(for: first) == 0)
        #expect(manager.slot(for: second) == 1)
        #expect(manager.assignedSlotCount == 2)
        #expect(AgentCursorPalette.hexValues[manager.slot(for: first)!] != AgentCursorPalette.hexValues[manager.slot(for: second)!])

        manager.retire(first)
        manager.display(.init(context: third, action: .scroll, point: CGPoint(x: 50, y: 60)))
        #expect(manager.slot(for: third) == 0)
        #expect(manager.activeSessionCount == 2)
    }

    @MainActor
    @Test func usesTranslucentRoundedVisualConstants() {
        #expect(AgentCursorOverlayManager.defaultOpacity == 0.78)
        #expect(AgentCursorOverlayManager.defaultOpacity > 0 && AgentCursorOverlayManager.defaultOpacity < 1)
        #expect(AgentCursorView.badgeCornerRadius == 10)
        #expect(AgentCursorView.borderWidth == 1.5)
        #expect(AgentCursorView.pointerCornerRadius > 0)
        #expect(AgentCursorPalette.hexValues.count == 8)

        let bounds = AgentCursorView.pointerPath().bounds
        // Pointer points top-left in flipped view coordinates: tip is at (minX, minY), body extends down-right.
        #expect(abs(bounds.minX - AgentCursorView.pointerTip.x) < 1.0)
        #expect(abs(bounds.minY - AgentCursorView.pointerTip.y) < 1.0)
        #expect(bounds.width > 12 && bounds.height > 20)

        let origin = AgentCursorPanel.frameOrigin(forAppKitPoint: CGPoint(x: 300, y: 500))
        #expect(origin.x == 300 - AgentCursorView.pointerTip.x)
        #expect(origin.y == 500 - (AgentCursorPanel.panelSize.height - AgentCursorView.pointerTip.y))

        let menuIcon = MenuBarController.makeStatusImage(paused: false, needsSetup: false)
        #expect(menuIcon.isTemplate)
        #expect(menuIcon.size == NSSize(width: 18, height: 18))
        #expect(MenuBarController.makeStatusImage(paused: true, needsSetup: true).isTemplate)
    }

    @MainActor
    @Test func persistsToggleAndDismissesImmediatelyWhenDisabled() {
        let suite = "AgentCursorOverlayTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        var windows: [RecordingCursorWindow] = []
        let manager = AgentCursorOverlayManager(
            defaults: defaults,
            windowFactory: {
                let window = RecordingCursorWindow()
                windows.append(window)
                return window
            },
            primaryDisplayHeight: 1000,
            inactivityTimeout: 60)
        let first = context("first", generation: 1)

        #expect(manager.isEnabled)
        manager.display(.init(context: first, action: .click, point: CGPoint(x: 40, y: 50)))
        #expect(windows.count == 1)
        #expect(windows[0].visible)

        manager.isEnabled = false
        #expect(!manager.isEnabled)
        #expect(!windows[0].visible)
        manager.display(.init(context: first, action: .click, point: CGPoint(x: 60, y: 70)))
        #expect(windows.count == 1)

        let restored = AgentCursorOverlayManager(
            defaults: defaults,
            windowFactory: { RecordingCursorWindow() },
            primaryDisplayHeight: 1000,
            inactivityTimeout: 60)
        #expect(!restored.isEnabled)
        restored.isEnabled = true
        restored.display(.init(context: first, action: .viewing, point: CGPoint(x: 80, y: 90)))
        #expect(restored.visibleSessionCount == 1)
        defaults.removePersistentDomain(forName: suite)
    }

    @Test func convertsQuartzCoordinatesAcrossDisplaysAndInvalidValues() {
        let primary = AgentCursorCoordinates.appKitPoint(fromQuartz: CGPoint(x: 100, y: 100), primaryDisplayHeight: 1000)
        let left = AgentCursorCoordinates.appKitPoint(fromQuartz: CGPoint(x: -1440, y: 100), primaryDisplayHeight: 1000)
        let right = AgentCursorCoordinates.appKitPoint(fromQuartz: CGPoint(x: 1920, y: 100), primaryDisplayHeight: 1000)
        let invalid = AgentCursorCoordinates.appKitPoint(fromQuartz: CGPoint(x: CGFloat.infinity, y: CGFloat.nan), primaryDisplayHeight: 1000)
        #expect(primary == CGPoint(x: 100, y: 900))
        #expect(left == CGPoint(x: -1440, y: 900))
        #expect(right == CGPoint(x: 1920, y: 900))
        #expect(invalid == .zero)
    }

    @MainActor
    @Test func integratedSessionsEmitObserveActManageAndRetireEvents() async throws {
        let fixture = CursorFixtureState()
        let sink = RecordingCursorSink()
        let context = context("cursor-flow", generation: 42)
        let sessions = IntegratedDesktopSessions(
            projector: SemanticEngine(),
            router: AppRoutingRegistry(),
            journal: RequestLedger(),
            oracle: SessionOracle { .init(locked: false, onConsole: true, loginDone: true) },
            permissions: PermissionProbe { .init(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied) },
            makeBackend: { CursorFixtureObserver() },
            makeBridge: {
                ObservationInputBridge(
                    makeDriver: { CursorFixtureDriver(fixture) },
                    focusedElement: { _, _ in CursorFixtureObserver.editor })
            },
            cursorSink: sink)

        let listed = await sessions.executeManage(arguments: ["op": .string("window.list")], context: context)
        let window = try #require(listed.structuredContent?["result"]?.arrayValue?.first?["window"])
        let observed = try await sessions.observe(["window": window], context: context)
        let receipt = try #require(observed.structuredContent?["receipt"])
        let act = await sessions.executeAct(
            arguments: [
                "receipt": receipt,
                "steps": .array([
                    .object(["op": .string("click"), "at": .array([.int(20), .int(10)])]),
                    .object(["op": .string("type"), "text": .string("hello")]),
                ]),
            ],
            context: context)
        #expect(!act.isError)
        let managed = await sessions.executeManage(
            arguments: ["op": .string("window.focus"), "window": window], context: context)
        #expect(!managed.isError)
        sessions.retire(context)

        #expect(sink.events.map(\.action) == [.viewing, .click, .typing, .manage("Focus")])
        #expect(sink.retired == [InputScope(context)])
        #expect(sink.events.allSatisfy { $0.point != nil })
    }

    @MainActor
    private func makeManager() -> AgentCursorOverlayManager {
        AgentCursorOverlayManager(
            defaults: UserDefaults(suiteName: "AgentCursorOverlayTests.\(UUID().uuidString)")!,
            windowFactory: { RecordingCursorWindow() },
            primaryDisplayHeight: 1000,
            inactivityTimeout: 60)
    }

    private func context(_ clientID: String, generation: UInt64) -> SessionContext {
        SessionContext(clientID: clientID, laneID: "desktop", laneKind: .desktop, generation: generation)
    }
}

@MainActor
private final class RecordingCursorWindow: AgentCursorOverlayWindow {
    var visible = false
    var points: [CGPoint] = []
    var labels: [String] = []
    var ripples = 0

    func show(atQuartz point: CGPoint, primaryDisplayHeight: CGFloat, color: NSColor, label: String, ripple: Bool) {
        visible = true
        points.append(point)
        labels.append(label)
        if ripple { ripples += 1 }
    }

    func hide(animated: Bool) { visible = false }
}

@MainActor
private final class RecordingCursorSink: AgentCursorOverlaySink {
    var events: [AgentCursorEvent] = []
    var retired: [InputScope] = []

    func display(_ event: AgentCursorEvent) { events.append(event) }
    func retire(_ context: SessionContext) { retired.append(InputScope(context)) }
}

private struct CursorFixtureObserver: BoundAXScanning {
    @MainActor static let root = AXUIElementCreateApplication(2_100_101)
    @MainActor static let editor = AXUIElementCreateApplication(2_100_102)

    func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) throws -> [WindowDescriptor] {
        [.init(
            handle: "fixture",
            windowID: 9,
            process: .init(pid: 2_100_101, startTimeMicros: 1, bundleID: "com.apple.TextEdit"),
            title: "Fixture",
            bounds: .init(x: 0, y: 0, width: 200, height: 100),
            documentID: "fixture-doc")]
    }

    func boundScan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> BoundAXScan? {
        let snapshot = SemanticSnapshot(
            laneAlias: lane,
            targetHandle: window.handle,
            revision: "rev",
            generation: window.generation,
            nodes: [.init(ref: "root", role: "AXWindow"), .init(ref: "editor", parentRef: "root", role: "AXTextArea", identifier: "editor")])
        return BoundAXScan(snapshot: snapshot) { node in node.ref == "root" ? Self.root : Self.editor }
    }

    func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> SemanticSnapshot? { throw cursorFixtureError }
    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload { throw cursorFixtureError }
}

@MainActor
private final class CursorFixtureState {
    var writes: [String] = []
}

@MainActor
private final class CursorFixtureDriver: ObservationRegisteringDriver {
    let state: CursorFixtureState
    var registered: (String, NativeInputObservation)?
    var listedWindows: [WindowDescriptor] = []

    init(_ state: CursorFixtureState) { self.state = state }

    func registerListedWindows(_ descriptors: [WindowDescriptor], context: SessionContext) throws { listedWindows = descriptors }

    func registerObservation(receipt: String, observation: NativeInputObservation, context: SessionContext) throws {
        registered = (receipt, observation)
    }

    func sessionCheck(context: SessionContext) throws {}

    func resolve(receipt: String, context: SessionContext) throws -> InputBinding {
        guard let (key, observation) = registered, key == receipt, observation.fresh() else { throw cursorFixtureError }
        let window = observation.descriptor
        return .init(target: .init(handle: window.handle, generation: window.generation, process: window.process, windowID: window.windowID), receipt: receipt, complete: observation.complete)
    }

    func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws {}

    func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext) throws -> PreparedInput? {
        PreparedInput(check: {}) { [state] fence in
            try fence.check()
            if let text = action.fields["text"]?.stringValue { state.writes.append(text) }
            return InputEffect(true)
        }
    }

    func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget {
        guard let window = listedWindows.first(where: { $0.handle == args["window"]?.stringValue }) else { throw cursorFixtureError }
        return .init(handle: window.handle, generation: window.generation, process: window.process, windowID: window.windowID)
    }

    func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue {
        if args["op"] == .string("app.list") { return .array([]) }
        throw cursorFixtureError
    }

    func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws -> PreparedInput {
        PreparedInput(check: {}) { fence in try fence.check(); return InputEffect(true) }
    }

    func sample(window: String, expect: InputArguments, context: SessionContext) -> VerificationSample { .unknown }
    func signal(until: InputArguments, context: SessionContext) -> Bool? { nil }
}

private var cursorFixtureError: MCLError { .init(code: .staleRef, message: "Cursor fixture rejected unexpected input.") }
