import ApplicationServices
import Foundation
import MCLContracts
import Testing
@testable import MCLDesktopInput

extension MCLDesktopInputTests {
    @Test func coordinateSpacesAreExplicitAndRefsStaySeparateFromLabels() throws {
        let window = WindowDescriptor(handle: "target", windowID: 3, process: .init(pid: 17, startTimeMicros: 1, bundleID: "app.test"), title: "Canvas",
            bounds: .init(x: -300, y: 40, width: 600, height: 200))
        let element = AXUIElementCreateApplication(17)
        let image = InputImageGeometry(width: 40, height: 20, crop: .init(x: 20, y: 30, width: 20, height: 10), imageID: "crop")
        for geometry: InputImageGeometry? in [nil, image] {
            let observed = NativeInputObservation(descriptor: window, window: element, responder: element, elements: [:], expires: .now + .seconds(5),
                complete: false, imageGeometry: geometry, fresh: { true }, point: { $0 == .string("e1") ? .zero : nil }, qualified: { _, _ in true })
            for number: Int64 in [-123, 40] {
                for token: JSONValue in [.array([.int(number), .int(60)]), .string(" \(number) , +60 ")] {
                    #expect(observed.point(for: token) == CGPoint(x: Int(number), y: 60))
                    #expect(try InputAction(.object(["op": .string("click"), "at": token])).references.isEmpty)
                }
            }
            #expect(observed.point(for: .object(["space": .string("window"), "x": .int(10), "y": .int(9)])) == CGPoint(x: -290, y: 49))
            var pixel: InputArguments = ["space": .string("image"), "x": .int(2), "y": .int(4)]
            for id in [nil, "crop", "old"] as [String?] {
                pixel["imageID"] = id.map(JSONValue.string)
                #expect(observed.point(for: .object(pixel)) == (geometry != nil && id != "old" ? CGPoint(x: -278.75, y: 72.25) : nil))
            }
            #expect(observed.point(for: .string("e1")) == .zero)
        }
        let drag = try InputAction(.object(["op": .string("drag"), "from": .string("0,10"), "to": .string("ax_end"), "points": .array([.string("e1"), .string("-1,2")])]))
        #expect(drag.references == ["e1", "ax_end"])
        #expect(try InputAction(.object(["op": .string("menu"), "path": .array([.string("File"), .string("New Note")])])).references.isEmpty)
    }

    @Test func opaqueCanvasNeedsTopmostWindowAndVerifiedPrivacy() throws {
        let target = InputTarget(handle: "canvas", generation: 1, process: .init(pid: 5, startTimeMicros: 1, bundleID: "test"), windowID: 9)
        var privacyChecks = 0
        func hit(_ status: AXError, _ element: Int?, _ pid: Int32, _ id: UInt32, scope: Int? = nil, secure: Bool = false) throws {
            try LiveMacOSInputDriver.verifyHit(status: status, hit: element, window: 1, scope: scope, expected: nil,
                topmost: LiveMacOSInputDriver.isTopmost(owner: pid, windowID: id, target: target), belongs: { $0 == $1 || ($0 == 2 && $1 == 1) },
                privacy: { privacyChecks += 1; if secure { throw failure(.secureTextField) } })
        }
        try hit(.success, 1, 5, 9); try hit(.success, 2, 5, 9)
        for status in [AXError.cannotComplete, .noValue, .attributeUnsupported] { try hit(status, nil, 5, 9) }
        #expect(privacyChecks == 4)
        for occluder: (Int32, UInt32) in [(5, 10), (6, 9)] {
            do { try hit(.success, 1, occluder.0, occluder.1); Issue.record("Occluder accepted") }
            catch let error as MCLError { #expect(error.code == .windowTargetUnverified && error.message == "hit_target_unverified") }
        }
        #expect(throws: MCLError.self) { try hit(.success, 3, 5, 9) }
        #expect(throws: MCLError.self) { try hit(.failure, nil, 5, 9) }
        #expect(throws: MCLError.self) { try hit(.noValue, nil, 5, 9, scope: 2) }
        #expect(throws: MCLError.self) { try hit(.cannotComplete, nil, 5, 9, secure: true) }
    }

    @Test func strokePreservesVerticesAndBalancesAnInterruptedDrag() async throws {
        let vertices = [CGPoint(x: -50, y: 20), CGPoint(x: 40, y: 20), CGPoint(x: 40, y: 140)]
        let path = LiveMacOSInputDriver.smoothDragPoints(vertices)
        #expect(path.first == vertices.first && path.last == vertices.last && path.contains(vertices[1]))
        #expect(zip(path, path.dropFirst()).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) <= 4.01 })
        let huge = (0..<34).map { CGPoint(x: $0 * 10_000, y: $0 % 2) }
        let bounded = LiveMacOSInputDriver.smoothDragPoints(huge)
        #expect(bounded.count <= 512 && bounded.filter(huge.contains) == huge)
        let events = try ([CGEventType.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp]).enumerated().map { index, type in
            try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: index, y: 0), mouseButton: .left))
        }
        var checks = 0, sleeps = 0, delivered: [CGEventType] = [], releasedAt: CGPoint?
        do {
            try await LiveMacOSInputDriver.postStroke(events, gate: { _ in checks += 1; if checks == 3 { throw CancellationError() } },
                send: { delivered.append($0.type); releasedAt = $0.location }, pause: { sleeps += 1 }, canRelease: { true })
            Issue.record("Interrupted stroke completed")
        } catch is CancellationError {}
        #expect(checks == 3 && sleeps == 2 && delivered == [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        #expect(releasedAt == CGPoint(x: 1, y: 0))
    }

    @Test func menuWalkUsesLiveLabelsAndRejectsAmbiguousOrDisabledItems() throws {
        func walk(_ entries: [String], disabled: Bool = false) throws -> String {
            try LiveMacOSInputDriver.walkMenu(["File", "New  Note..."], root: "menubar", children: { $0 == "menubar" ? ["File"] : entries }, title: { $0 },
                validate: { _, leaf in if disabled && leaf { throw failure(.staleRef, "menu_item_disabled") } }, submenu: { _ in "file-menu" })
        }
        #expect(try walk(["New Note…"]) == "New Note…")
        for (entries, disabled, cause) in [([], false, "menu_item_not_found"), (["New Note…", "New Note..."], false, "menu_path_ambiguous"), (["New Note…"], true, "menu_item_disabled")] {
            do { _ = try walk(entries, disabled: disabled); Issue.record("Menu refusal missing") }
            catch let error as MCLError { #expect(error.message == cause) }
        }
    }

    @Test func appResolverUsesExactNamesAndReportsCandidateIdentities() throws {
        let apps: [LiveMacOSInputDriver.ResolvedApp] = [.init(bundleID: "com.apple.Notes", names: ["Notes"]), .init(bundleID: "test.affinity", names: ["Affinity"])]
        for (name, id) in [("Notes", "com.apple.Notes"), ("affinity.APP", "test.affinity"), ("com.apple.notes", "com.apple.Notes")] {
            #expect(try LiveMacOSInputDriver.resolveAppName(name, inventory: apps + apps) == id)
        }
        #expect(throws: MCLError.self) { try LiveMacOSInputDriver.resolveAppName("/Applications/Notes.app", inventory: apps) }
        #expect(throws: MCLError.self) { try LiveMacOSInputDriver.resolveAppName("Affin", inventory: apps) }
        do { _ = try LiveMacOSInputDriver.resolveAppName("Notes", inventory: apps + [.init(bundleID: "other.notes", names: ["Notes"])]); Issue.record("Expected ambiguity") }
        catch let error as MCLError { #expect(error.code == .ambiguousTarget && error.details?["candidates"] == .array([.string("com.apple.Notes"), .string("other.notes")])) }
    }

    @Test func requestlessCallsRepeatAndGeometryWithoutFieldsIsReadOnly() async throws {
        let fixture = Fixture()
        var action = fixture.args(fixture.press); action.removeValue(forKey: "requestID")
        let first = await fixture.act(action), second = await fixture.act(action)
        #expect(first?["requestID"] != second?["requestID"] && fixture.driver.wrote.count == 2)
        action["requestID"] = .string("intent")
        let third = await fixture.act(action), replay = await fixture.act(action)
        #expect(third == replay && fixture.driver.wrote.count == 3)
        let geometry = await fixture.manage(["op": .string("window.geometry"), "window": .string("win")])
        #expect(geometry?["result"] != nil && fixture.driver.managementReads == 1 && fixture.driver.managementWrites == 0)
        let launch: InputArguments = ["op": .string("app.launch"), "app": .string("Notes")]
        _ = await fixture.manage(launch, fixture.context(foreground: false)); _ = await fixture.manage(launch, fixture.context(foreground: false))
        #expect(fixture.driver.managementWrites == 2)
        let start = fixture.time.now
        #expect(try await settledInput(InputFence(checkBody: {}), clock: fixture.time.clock, timeout: 2) { fixture.time.now - start >= 1.8 })
    }
}
