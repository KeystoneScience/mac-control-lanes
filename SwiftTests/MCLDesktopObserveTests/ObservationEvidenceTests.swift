import ApplicationServices
import Foundation
import MCLContracts
import Synchronization
import Testing
import os
@testable import MCLDesktopObserve

private final class BoundFixture: BoundAXScanning, PrivacyScanning, DialogLocating {
    let base: FixtureBackend
    let resolutions = Mutex<[String]>([])
    let time = Mutex(ContinuousClock.now)
    let beforeCapture: @Sendable () async -> Void
    let dialogID = Mutex<UInt32?>(nil), capturedIDs = Mutex<[UInt32]>([])

    func dialogTarget(_ window: WindowDescriptor) throws -> UInt32? { dialogID.withLock { $0 } }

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
    func privacyCheck(window: WindowDescriptor) throws -> (secure: Bool, complete: Bool) {
        if base.state.withLock({ $0.secureAfterCapture && $0.captureCalls > 0 }) { return (true, true) }
        return try AXScanner().privacy(base.tree, roots: [0], window: window, expired: { false })
    }
    func boundScan(window: WindowDescriptor, surface: DesktopSurface, lane: String) -> BoundAXScan? {
        scan(window: window, surface: surface, lane: lane).map { snapshot in
            let refs = Dictionary(uniqueKeysWithValues: snapshot.nodes.enumerated().map { ($1.ref, "e\($0 + 1)") })
            let remapped = SemanticSnapshot(laneAlias: snapshot.laneAlias, targetHandle: snapshot.targetHandle,
                revision: snapshot.revision, generation: snapshot.generation, complete: snapshot.complete,
                truncatedBy: snapshot.truncatedBy, nodes: snapshot.nodes.map { node in
                    SemanticNode(ref: refs[node.ref]!, parentRef: node.parentRef.flatMap { refs[$0] }, role: node.role,
                                 subrole: node.subrole, label: node.label, value: node.value, identifier: node.identifier,
                                 focused: node.focused, selected: node.selected, enabled: node.enabled, checked: node.checked,
                                 secure: node.secure, visible: node.visible, actions: node.actions, bounds: node.bounds,
                                 childCount: node.childCount, extraState: node.extraState)
                })
            let handles = OSAllocatedUnfairLock(uncheckedState: Dictionary(uniqueKeysWithValues: remapped.nodes.map {
                ($0.ref, $0.parentRef == nil ? AXUIElementCreateSystemWide() : AXUIElementCreateApplication(window.process.pid))
            }))
            return BoundAXScan(snapshot: remapped) { node in
                self.resolutions.withLock { $0.append(node.ref) }
                return try handles.withLockUnchecked { try #require($0[node.ref]) }
            }
        }
    }
    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload {
        await beforeCapture()
        capturedIDs.withLock { $0.append(window.windowID) }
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
    @Test func nativeAliasesTrackAXIdentityAcrossReorderingAndNeverRecycleRetiredRefs() {
        let backend = NativeDesktopObservationBackend()
        let first = AXUIElementCreateApplication(1001), second = AXUIElementCreateApplication(1002)
        func aliases(_ window: String, _ elements: [AXUIElement]) -> [String] {
            backend.scanAliases(window: window, surface: .window) { reference in elements.map(reference) }.0
        }
        #expect(aliases("first", [first, second, first]) == ["e1", "e2", "e1"])
        #expect(aliases("first", [second, first]) == ["e2", "e1"])
        #expect(aliases("second", [second]) == ["e3"])
        #expect(aliases("first", [first]) == ["e1"])
        #expect(aliases("first", [first, second]) == ["e1", "e4"])
    }

    @Test func standaloneDialogBindsAndCapturesItsOwnWindow() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (receipt, main) = try await observe(service)
        let modal = WindowDescriptor(handle: "", windowID: 82, process: main.window.process, title: "Export", bounds: main.window.bounds)
        backend.base.state.withLock { $0.rows.append(modal) }
        backend.dialogID.withLock { $0 = modal.windowID }
        let result = try await service.observeWindow(windowHandle: main.window.handle, surface: "dialog", includeImage: true, context: fixtureContext) { evidence in
            #expect(evidence.surface == .dialog && evidence.window.windowID == modal.windowID)
            #expect(evidence.window.handle != main.window.handle && evidence.imageGeometry != nil)
        }
        #expect(result.structuredContent?["inputReceipt"] == .bool(true) && result.content.count == 2)
        #expect(backend.capturedIDs.withLock { $0 } == [modal.windowID])
        #expect(try await resolved(main, receipt, "e2"))
    }

    @Test func failedRegistrationsCannotEvictCanvasAuthority() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (receipt, canvas) = try await observe(service)
        for _ in 0..<18 {
            let result = try await service.observeWindow(windowHandle: canvas.window.handle, context: fixtureContext) { _ in throw staleEvidence() }
            #expect(result.structuredContent?["inputReceipt"] == .bool(false))
            let refused = try #require(result.structuredContent?["receipt"]?.stringValue)
            await expectCode(.staleRef) { _ = try await service.lastObservationEvidence(for: refused, context: fixtureContext) }
        }
        #expect(try await resolved(canvas, receipt, "e2"))
    }

    @Test func privacyCoverageIsIndependentOfThe64NodeProjection() async throws {
        for secure in [false, true] {
            var rows = Dictionary(uniqueKeysWithValues: (1...100).map { ($0, TreeRow(role: "AXGroup")) })
            rows[0] = TreeRow(role: "AXWindow", children: Array(1...100))
            if secure { rows[100] = TreeRow(role: "AXTextField", subrole: "AXSecureTextField", value: "withheld") }
            let backend = BoundFixture(FixtureBackend(FixtureTree(rows))), service = backend.service()
            let (receipt, evidence) = try await observe(service, image: true)
            #expect(evidence.nodes.count == 64 && !evidence.complete)
            #expect(evidence.nodes.allSatisfy { !$0.secure })
            #expect((evidence.imageGeometry == nil) == secure)
            #expect(backend.base.state.withLock { $0.captureCalls } == (secure ? 0 : 1))
            #expect(!backend.base.tree.detailReads.withLock { $0.contains(100) })
            #expect(try await service.lastObservationEvidence(for: receipt, context: fixtureContext).receipt == receipt)
        }
    }

    @Test func hotProjectionSurvivesLRUEvictionButCannotRestoreStaleAuthority() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (first, oldEvidence) = try await observe(service)
        func next(_ baseline: String? = nil) async throws -> (String, String?) {
            let result = try await service.observeWindow(windowHandle: oldEvidence.window.handle, sinceReceipt: baseline, context: fixtureContext)
            return (try #require(result.structuredContent?["receipt"]?.stringValue), result.structuredContent?["mode"]?.stringValue)
        }
        let (second, _) = try await next()
        for _ in 2..<64 { _ = try await next() }
        #expect(try await next(first).1 == "same")
        #expect(try await next(second).1 == "full")
        #expect(try await next(first).1 == "same")
        await expectCode(.staleRef) { _ = try await service.lastObservationEvidence(for: first, context: fixtureContext) }
        await expectCode(.staleRef) { _ = try await resolved(oldEvidence, first, "e2") }
    }

    @Test func evictingTheColdestReferenceTableAndRevokingALeaseReleaseBindings() {
        final class Token: Sendable {}
        var cache = ObservationLRU<Int, Token>(capacity: 2)
        cache.insert(Token(), for: 1); cache.insert(Token(), for: 2)
        weak var cold: Token?, hot: Token?
        cold = cache.value(for: 2); hot = cache.value(for: 1)
        cache.insert(Token(), for: 3)
        #expect(cold == nil && hot != nil && cache.value(for: 2) == nil)
        let lease = ObservationLease { .now }
        weak var held: Token?
        do {
            let token = Token()
            held = token
            lease.bind { _ in withExtendedLifetime(token) { AXUIElementCreateApplication(.max) } }
        }
        #expect(held != nil)
        lease.revoke()
        #expect(held == nil)
        #expect(throws: MCLError.self) { try lease.check() }
    }

    @Test func receiptResolvesOnlyItsCapturedRefAndImageGeometry() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (receipt, evidence) = try await observe(service, image: true)
        #expect(evidence.receipt == receipt && evidence.generation == fixtureContext.generation && evidence.documentID == "note:42")
        #expect(evidence.window.windowID == 81 && evidence.complete && evidence.nodes.map(\.ref) == ["e1", "e2"])
        #expect(evidence.imageGeometry?.width == 30 && evidence.imageGeometry?.height == 20)
        #expect(evidence.imageGeometry?.cropOrigin == RectValue(x: 10, y: 10, width: 30, height: 20))
        #expect(evidence.isCurrent(context: fixtureContext))
        #expect(try await resolved(evidence, receipt, "e2"))
        await expectCode(.staleRef) { _ = try await resolved(evidence, receipt, "other") }
        await expectCode(.staleRef) { _ = try await resolved(evidence, "other", "e2") }
        #expect(backend.resolutions.withLock { $0 } == ["e2"])
    }

    @Test func wrongClientOrGenerationCannotResolveAnObservedElement() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (receipt, evidence) = try await observe(service)
        for other in [SessionContext(clientID: "intruder", laneID: "mac", laneKind: .desktop),
                      SessionContext(clientID: "owner", laneID: "mac", laneKind: .desktop, generation: 2)] {
            await expectCode(.staleRef) { _ = try await service.lastObservationEvidence(for: receipt, context: other) }
            await expectCode(.staleRef) { _ = try await resolved(evidence, receipt, "e2", context: other) }
            #expect(!evidence.isCurrent(context: other))
        }
        backend.base.state.withLock { $0.rows = [fixtureWindow(generation: 2)] }
        await expectCode(.staleRef) { _ = try await resolved(evidence, receipt, "e2") }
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
        #expect(try await service.lastObservationEvidence(for: first, context: fixtureContext).expires == old.expires)
        await expectCode(.staleRef) { _ = try await resolved(old, second, "e2") }
        let current = try await service.lastObservationEvidence(for: second, context: fixtureContext)
        backend.time.withLock { $0 = current.expires }
        await expectCode(.staleRef) { _ = try await resolved(current, second, "e2") }
        await expectCode(.staleRef) { _ = try await resolved(old, first, "e2") }
        #expect(backend.resolutions.withLock { $0.isEmpty })
    }

    @Test func documentChangeRevokesEvidenceWithoutRecyclingHandle() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (receipt, old) = try await observe(service)
        backend.base.state.withLock { $0.rows = [fixtureWindow(document: "note:43")] }
        await expectCode(.staleRef) { _ = try await resolved(old, receipt, "e2") }
        let (_, fresh) = try await observe(service)
        #expect(fresh.window.handle == old.window.handle && fresh.documentID == "note:43")
    }

    @Test func observedLockAndPrivacyChangeInvalidateHeldEvidence() async throws {
        let backend = BoundFixture(), service = backend.service()
        let (first, old) = try await observe(service)
        backend.base.state.withLock { $0.evidence = SessionEvidence(locked: true, onConsole: true, loginDone: true) }
        #expect(service.currentStatus().sessionState == .locked)
        backend.base.state.withLock { $0.evidence = activeEvidence; $0.secureAfterCapture = true }
        await expectCode(.staleRef) { _ = try await resolved(old, first, "e2") }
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
        #expect(try await resolved(evidence, fresh, "e2"))
    }
}
