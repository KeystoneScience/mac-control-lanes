import ApplicationServices
import Foundation
import MCLContracts
import Synchronization
import Testing
import os
@testable import MCLDesktopObserve

private final class BoundFixture: BoundAXScanning {
    let base: FixtureBackend
    let resolutions = Mutex<[String]>([])
    let time = Mutex(ContinuousClock.now)
    let beforeCapture: @Sendable () async -> Void

    init(_ base: FixtureBackend = FixtureBackend(), beforeCapture: @escaping @Sendable () async -> Void = {}) {
        self.base = base; self.beforeCapture = beforeCapture
    }

    func service() -> DesktopObserverService {
        DesktopObserverService(context: fixtureContext, projector: FixtureProjector(),
            oracle: SessionOracle { self.base.state.withLock { $0.evidence } },
            permissions: PermissionProbe { self.base.state.withLock { $0.grants } }, backend: self, now: { self.time.withLock { $0 } })
    }

    func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) -> [WindowDescriptor] {
        base.inventory(bundleID: bundleID, windowID: windowID, accessibility: accessibility)
    }
    func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) -> SemanticSnapshot? {
        base.scan(window: window, surface: surface, lane: lane)
    }
    func boundScan(window: WindowDescriptor, surface: DesktopSurface, lane: String) -> BoundAXScan? {
        scan(window: window, surface: surface, lane: lane).map { snapshot in
            let handles = OSAllocatedUnfairLock(uncheckedState: Dictionary(uniqueKeysWithValues: snapshot.nodes.map {
                ($0.ref, $0.parentRef == nil ? AXUIElementCreateSystemWide() : AXUIElementCreateApplication(window.process.pid))
            }))
            return BoundAXScan(snapshot: snapshot) { node in
                self.resolutions.withLock { $0.append(node.ref) }
                return try handles.withLockUnchecked { try #require($0[node.ref]) }
            }
        }
    }
    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload {
        await beforeCapture()
        return try await base.capture(window: window, crop: crop, maxEdge: maxEdge, preflight: preflight)
    }
}

private func observe(_ service: DesktopObserverService, image: Bool = false) async throws -> (String, ObservationEvidence) {
    let window = try #require(try await service.listWindows(appBundleID: nil).first)
    let result = try await service.observeWindow(windowHandle: window.handle, includeImage: image,
        crop: image ? RectValue(x: 10, y: 10, width: 30, height: 20) : nil, maxEdge: image ? 30 : nil, context: fixtureContext)
    let receipt = try #require(result.structuredContent?["receipt"]?.stringValue)
    return (receipt, try await service.lastObservationEvidence(for: receipt, context: fixtureContext))
}

@MainActor private func resolved(_ evidence: ObservationEvidence, _ receipt: String, _ ref: String,
                                 context: SessionContext = fixtureContext) throws -> Bool {
    let element = try evidence.resolveLiveAXElement(receipt: receipt, ref: ref, context: context)
    return CFEqual(element, AXUIElementCreateApplication(evidence.window.process.pid))
}

extension MCLDesktopObserveTests {
    @Test func receiptResolvesOnlyItsCapturedRefAndImageGeometry() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (receipt, evidence) = try await observe(service, image: true)
        #expect(evidence.receipt == receipt && evidence.generation == fixtureContext.generation && evidence.documentID == "note:42")
        #expect(evidence.window.windowID == 81 && evidence.complete && evidence.nodes.map(\.ref) == ["r0", "r1"])
        #expect(evidence.imageGeometry?.width == 30 && evidence.imageGeometry?.height == 20)
        #expect(evidence.imageGeometry?.cropOrigin == RectValue(x: 10, y: 10, width: 30, height: 20))
        #expect(evidence.isCurrent(context: fixtureContext))
        #expect(try await resolved(evidence, receipt, "r1"))
        await expectCode(.staleRef) { _ = try await resolved(evidence, receipt, "other") }
        await expectCode(.staleRef) { _ = try await resolved(evidence, "other", "r1") }
        #expect(backend.resolutions.withLock { $0 } == ["r1"])
    }

    @Test func wrongClientOrGenerationCannotResolveAnObservedElement() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (receipt, evidence) = try await observe(service)
        for other in [SessionContext(clientID: "intruder", laneID: "mac", laneKind: .desktop),
                      SessionContext(clientID: "owner", laneID: "mac", laneKind: .desktop, generation: 2)] {
            await expectCode(.staleRef) { _ = try await service.lastObservationEvidence(for: receipt, context: other) }
            await expectCode(.staleRef) { _ = try await resolved(evidence, receipt, "r1", context: other) }
            #expect(!evidence.isCurrent(context: other))
        }
        backend.base.state.withLock { $0.rows = [fixtureWindow(generation: 2)] }
        await expectCode(.staleRef) { _ = try await resolved(evidence, receipt, "r1") }
        backend.base.state.withLock { $0.rows = [fixtureWindow()] }
        #expect(!evidence.isCurrent(context: fixtureContext))
        #expect(backend.resolutions.withLock { $0.isEmpty })
    }

    @Test func secureNodeNeverReachesTheNativeResolver() async throws {
        let backend = BoundFixture(FixtureBackend(FixtureTree([0: TreeRow(role: "AXWindow", children: [1]),
            1: TreeRow(role: "AXTextField", subrole: "AXSecureTextField", value: "never read")])))
        let service = backend.service()
        let (receipt, evidence) = try await observe(service, image: true)
        let secureNode = evidence.nodes.first(where: \.secure)
        let node = try #require(secureNode)
        #expect(node.value == nil && evidence.imageGeometry == nil)
        await expectCode(.secureTextField) { _ = try await resolved(evidence, receipt, node.ref) }
        #expect(backend.resolutions.withLock { $0.isEmpty })
    }

    @Test func evidenceCannotBeReboundOrExtendedByReadingIt() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (first, old) = try await observe(service)
        let result = try await service.observeWindow(windowHandle: old.window.handle, sinceReceipt: first, context: fixtureContext)
        let second = try #require(result.structuredContent?["receipt"]?.stringValue)
        #expect(second != first && result.structuredContent?["mode"] == .string("same"))
        await expectCode(.staleRef) { _ = try await service.lastObservationEvidence(for: first, context: fixtureContext) }
        await expectCode(.staleRef) { _ = try await resolved(old, first, "r1") }
        let current = try await service.lastObservationEvidence(for: second, context: fixtureContext)
        backend.time.withLock { $0 = current.expires }
        await expectCode(.staleRef) { _ = try await resolved(current, second, "r1") }
        #expect(backend.resolutions.withLock { $0.isEmpty })
    }

    @Test func observedLockAndPrivacyChangeInvalidateHeldEvidence() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (first, old) = try await observe(service)
        backend.base.state.withLock { $0.evidence = SessionEvidence(locked: true, onConsole: true, loginDone: true) }
        #expect(service.currentStatus().sessionState == .locked)
        backend.base.state.withLock { $0.evidence = activeEvidence; $0.secureAfterCapture = true }
        await expectCode(.staleRef) { _ = try await resolved(old, first, "r1") }
        let window = try #require(try await service.listWindows(appBundleID: nil).first)
        let result = try await service.observeWindow(windowHandle: window.handle, includeImage: true, context: fixtureContext)
        let receipt = try #require(result.structuredContent?["receipt"]?.stringValue)
        #expect(result.structuredContent?["imageOmission"] == .string("privacy_changed"))
        await expectCode(.staleRef) { _ = try await service.lastObservationEvidence(for: receipt, context: fixtureContext) }
    }

    @Test func slowerObservationCannotReinstateAnOlderBinding() async throws {
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let backend = BoundFixture {
            entered.continuation.yield(())
            for await _ in release.stream { break }
        }
        let service = backend.service(), window = try #require(try await service.listWindows(appBundleID: nil).first)
        async let older = service.observeWindow(windowHandle: window.handle, includeImage: true, context: fixtureContext)
        for await _ in entered.stream { break }
        defer { release.continuation.finish(); entered.continuation.finish() }
        let (fresh, evidence) = try await observe(service)
        release.continuation.yield(())
        let result = try await older
        let stale = try #require(result.structuredContent?["receipt"]?.stringValue)
        await expectCode(.staleRef) { _ = try await service.lastObservationEvidence(for: stale, context: fixtureContext) }
        #expect(try await resolved(evidence, fresh, "r1"))
    }
}
