import ApplicationServices
import Foundation
import MCLContracts
import MCLRouting
import MCLSemantics
import Testing
@testable import MCLDesktopInput
@testable import MCLDesktopObserve

@Suite("Integrated broker flows") struct MacControlLanesAppTestsIntegration {
    @MainActor @Test func firstObservedReceiptDrivesTypeAndVerification() async throws {
        let fixture = DesktopFixtureState()
        let context = SessionContext(clientID: "paired", laneID: "desktop", laneKind: .desktop, generation: 43)
        let sessions = IntegratedDesktopSessions(projector: SemanticEngine(), router: AppRoutingRegistry(), journal: RequestLedger(),
            oracle: SessionOracle { .init(locked: false, onConsole: true, loginDone: true) },
            permissions: PermissionProbe { .init(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied) },
            leases: ForegroundLeaseManager(), makeBackend: { DesktopFixtureObserver() }, makeBridge: {
                ObservationInputBridge(makeDriver: { DesktopFixtureDriver(fixture) }, focusedElement: { _, _ in DesktopFixtureObserver.editor })
            })
        let listed = await sessions.executeManage(arguments: ["op": .string("window.list")], context: context)
        let firstWindow = try #require(listed.structuredContent?["result"]?.arrayValue?.first)
        #expect(firstWindow["title"] == .string("Fixture"))
        #expect(firstWindow["onScreen"] == .bool(true))
        let window = try #require(firstWindow["window"])
        var previous: JSONValue?
        for find in [false, true] {
            var args = ["window": window]
            if find { args["find"] = .object(["role": .string("AXTextArea")]) }
            let observation = try await sessions.observe(args, context: context)
            #expect(observation.structuredContent?["inputReceipt"] == .bool(true))
            let receipt = try #require(observation.structuredContent?["receipt"])
            let step: JSONValue = .array([.object(["op": .string("type"), "text": .string(find ? "second" : "first")])])
            if let previous {
                let retained = await sessions.executeAct(arguments: ["receipt": previous, "steps": step], context: context)
                #expect(!retained.isError)
            }
            let act = await sessions.executeAct(arguments: ["receipt": receipt, "steps": step], context: context)
            #expect(!act.isError, "\(act)")
            let predicate: JSONValue = .object(["match": .object(["id": .string("editor")]), "value": .string(find ? "second" : "first")])
            let verified = await sessions.executeVerifyState(arguments: ["window": window, "expect": .object(["elements": .array([predicate])]), "timeoutMs": .int(1200)], context: context)
            #expect(verified.structuredContent?["state"] == .string("satisfied"))
            previous = receipt
        }
        #expect(fixture.writes == ["first", "second", "second"])
    }

    @MainActor @Test func windowListAcceptsBundleIDsRegistersHandlesAndReturnsState() async throws {
        let fixture = DesktopFixtureState()
        var bridgeDriver: DesktopFixtureDriver?
        let context = SessionContext(clientID: "paired", laneID: "desktop", laneKind: .desktop, generation: 44)
        let sessions = IntegratedDesktopSessions(projector: SemanticEngine(), router: AppRoutingRegistry(), journal: RequestLedger(),
            oracle: SessionOracle { .init(locked: false, onConsole: true, loginDone: true) },
            permissions: PermissionProbe { .init(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied) },
            makeBackend: { DesktopFixtureObserver() }, makeBridge: {
                let driver = DesktopFixtureDriver(fixture)
                bridgeDriver = driver
                return ObservationInputBridge(makeDriver: { driver }, focusedElement: { _, _ in DesktopFixtureObserver.editor })
            })
        let listed = await sessions.executeManage(
            arguments: ["op": .string("window.list"), "app": .string("com.apple.TextEdit")], context: context)
        let row = try #require(listed.structuredContent?["result"]?.arrayValue?.first)
        #expect(!listed.isError)
        #expect(row["app"] == .string("com.apple.TextEdit"))
        #expect(row["minimized"] == .bool(false))
        #expect(row["bounds"] == .array([.int(0), .int(0), .int(200), .int(100)]))
        #expect(bridgeDriver?.listedWindows.map(\.windowID) == [9])
        let tokenListed = await sessions.executeManage(
            arguments: ["op": .string("window.list"), "app": .string("app_textedit")], context: context)
        #expect(!tokenListed.isError)
    }

    @MainActor @Test func windowActionsAndCanvasReceiptSurvivePaletteFindAndMissingDialog() async throws {
        let fixture = DesktopFixtureState(), context = SessionContext(clientID: "paired", laneID: "desktop", laneKind: .desktop)
        let sessions = IntegratedDesktopSessions(projector: SemanticEngine(), router: AppRoutingRegistry(), journal: RequestLedger(),
            oracle: SessionOracle { .init(locked: false, onConsole: true, loginDone: true) },
            permissions: PermissionProbe { .init(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied) },
            leases: ForegroundLeaseManager(), makeBackend: { DesktopFixtureObserver(includePalette: true) }, makeBridge: {
                ObservationInputBridge(makeDriver: { DesktopFixtureDriver(fixture) }, focusedElement: { _, _ in DesktopFixtureObserver.editor })
            }, cursorSink: nil)
        let inventory = await sessions.executeManage(arguments: ["op": .string("window.list")], context: context)
        let rows = try #require(inventory.structuredContent?["result"]?.arrayValue)
        let main = try #require(rows.first?["window"]), palette = try #require(rows.last?["window"])
        let edit = JSONValue.object(["op": .string("type"), "text": .string("stroke")])
        let unissued = await sessions.executeAct(arguments: ["window": main, "steps": .object(["op": .string("click"), "at": .string("unissued")])], context: context)
        #expect(unissued.isError)
        let first = await sessions.executeAct(arguments: ["window": main, "steps": edit], context: context)
        let receipt = try #require(first.structuredContent?["baseReceipt"])
        #expect(!first.isError && main != palette)
        _ = try await sessions.observe(["window": palette], context: context)
        await #expect(throws: MCLError.self) { try await sessions.observe(["window": main, "surface": .string("dialog")], context: context) }
        _ = try await sessions.observe(["window": main, "find": .object(["role": .string("AXTextArea")])], context: context)
        #expect(!(await sessions.executeAct(arguments: ["receipt": receipt, "steps": edit], context: context)).isError)
        #expect(fixture.writes == ["stroke", "stroke"])
    }

    @MainActor @Test func unfocusedObservationStillRegistersAnInputReceipt() async throws {
        let fixture = DesktopFixtureState()
        let context = SessionContext(clientID: "paired", laneID: "desktop", laneKind: .desktop, generation: 45)
        let sessions = IntegratedDesktopSessions(projector: SemanticEngine(), router: AppRoutingRegistry(), journal: RequestLedger(),
            oracle: SessionOracle { .init(locked: false, onConsole: true, loginDone: true) },
            permissions: PermissionProbe { .init(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied) },
            makeBackend: { DesktopFixtureObserver() }, makeBridge: {
                let driver = DesktopFixtureDriver(fixture, expectedResponder: DesktopFixtureObserver.root)
                return ObservationInputBridge(makeDriver: { driver }, focusedElement: { _, _ in throw fixtureError })
            })
        let listed = await sessions.executeManage(arguments: ["op": .string("window.list")], context: context)
        let window = try #require(listed.structuredContent?["result"]?.arrayValue?.first?["window"])
        let observed = try await sessions.observe(["window": window], context: context)
        #expect(observed.structuredContent?["inputReceipt"] == .bool(true))
    }
}

private struct DesktopFixtureObserver: BoundAXScanning {
    var includePalette = false
    @MainActor static let root = AXUIElementCreateApplication(2_100_001), editor = AXUIElementCreateApplication(2_100_002)
    func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) throws -> [WindowDescriptor] {
        (includePalette ? [UInt32(9), 10] : [UInt32(9)]).filter { windowID == nil || $0 == windowID }.map { id in
            .init(handle: "fixture", windowID: id, process: .init(pid: 2_100_001, startTimeMicros: 1, bundleID: "com.apple.TextEdit"),
                  title: id == 9 ? "Fixture" : "Tools", bounds: .init(x: 0, y: 0, width: 200, height: 100), documentID: "fixture-doc")
        }
    }
    func boundScan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> BoundAXScan? {
        if surface == .dialog { return nil }
        let snapshot = SemanticSnapshot(laneAlias: lane, targetHandle: window.handle, revision: "rev", generation: window.generation,
            nodes: [.init(ref: "root", role: "AXWindow"), .init(ref: "editor", parentRef: "root", role: "AXTextArea", identifier: "editor")])
        return BoundAXScan(snapshot: snapshot) { node in node.ref == "root" ? Self.root : Self.editor }
    }
    func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) throws -> SemanticSnapshot? { throw fixtureError }
    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload { throw fixtureError }
}

private var fixtureError: MCLError { .init(code: .staleRef, message: "Fixture rejected unexpected input.") }
@MainActor private final class DesktopFixtureState { var writes: [String] = [] }

@MainActor private final class DesktopFixtureDriver: ObservationRegisteringDriver {
    let state: DesktopFixtureState
    let expectedResponder: AXUIElement
    var registered: [String: NativeInputObservation] = [:]
    var listedWindows: [WindowDescriptor] = []
    init(_ state: DesktopFixtureState, expectedResponder: AXUIElement = DesktopFixtureObserver.editor) {
        self.state = state
        self.expectedResponder = expectedResponder
    }
    func registerListedWindows(_ descriptors: [WindowDescriptor], context: SessionContext) throws {
        listedWindows = descriptors
    }
    func registerObservation(receipt: String, observation: NativeInputObservation, context: SessionContext) throws {
        guard observation.descriptor.generation == context.generation, observation.window == DesktopFixtureObserver.root,
              observation.responder == expectedResponder else { throw fixtureError }
        registered[receipt] = observation
    }
    func sessionCheck(context: SessionContext) throws {}
    func resolve(receipt: String, context: SessionContext) throws -> InputBinding {
        guard let observation = registered[receipt], observation.fresh() else { throw fixtureError }
        let window = observation.descriptor
        return .init(target: .init(handle: window.handle, generation: window.generation, process: window.process, windowID: window.windowID), receipt: receipt, complete: observation.complete)
    }
    func validate(_ action: InputAction, binding: InputBinding, context: SessionContext) throws {
        guard try resolve(receipt: binding.receipt, context: context).target == binding.target,
              registered[binding.receipt]?.elements["editor"] == DesktopFixtureObserver.editor else { throw fixtureError }
    }
    func prepare(_ action: InputAction, tier: DispatchTier, binding: InputBinding, context: SessionContext) throws -> PreparedInput? {
        guard let observation = registered[binding.receipt], observation.qualified(action, tier), let text = action.fields["text"]?.stringValue else { return nil }
        return PreparedInput(check: { try self.validate(action, binding: binding, context: context) }) { fence in
            try fence.check(); self.state.writes.append(text); return InputEffect(true)
        }
    }
    func sample(window: String, expect: InputArguments, context: SessionContext) -> VerificationSample {
        guard registered.values.contains(where: { $0.descriptor.handle == window }), let text = state.writes.last,
              expect["elements"]?.arrayValue?.first?["value"] == .string(text) else { return .unsatisfied }
        return .satisfied(text)
    }
    func manageTarget(_ args: InputArguments, context: SessionContext) throws -> InputTarget { throw fixtureError }
    func readManagement(_ args: InputArguments, context: SessionContext) throws -> JSONValue {
        if args["op"] == .string("app.list") {
            return .array([.object(["app": .string("app_textedit"), "bundleId": .string("com.apple.TextEdit")])])
        }
        throw fixtureError
    }
    func prepareManagement(_ args: InputArguments, target: InputTarget, context: SessionContext) throws -> PreparedInput { throw fixtureError }
    func signal(until: InputArguments, context: SessionContext) -> Bool? { nil }
}
