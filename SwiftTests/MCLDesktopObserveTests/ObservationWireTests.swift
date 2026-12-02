import Foundation
import MCLContracts
import Testing

@testable import MCLDesktopObserve

@Suite struct MCLDesktopObserveWireTests {
    @Test func observeAndStatusWireBytes() async throws {
        let backend = FixtureBackend(FixtureTree([0: TreeRow(role: "AXWindow", title: "Révision 📝")]))
        let service = backend.service()
        let window = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        let observed = try await service.observeWindow(windowHandle: window, context: fixtureContext)
        #expect(observed.content == [.text("Révision 📝")])
        let denied = PermissionSnapshot(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied)
        backend.state.withLock { $0.grants = denied }
        let withheld = try await service.observeWindow(windowHandle: window, includeImage: true, context: fixtureContext)
        #expect(withheld.structuredContent?["imageOmission"] == .string("screen_recording_denied"))

        let report = service.currentStatus()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let structured = try JSONDecoder().decode(JSONValue.self, from: encoder.encode(report))
        let hostStatusEnvelope = MCPCallResult.text("host · \(report.sessionState.rawValue)", structured: structured)
        #expect(try encoder.encode(observed).count == 216)
        #expect(try encoder.encode(withheld).count == 268)
        #expect(try encoder.encode(hostStatusEnvelope).count == 355)
    }
}
