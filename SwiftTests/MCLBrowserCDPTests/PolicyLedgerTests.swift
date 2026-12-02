import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

@Suite struct PolicyLedgerTests {
    private let root = URL(fileURLWithPath: "/unused/offline-fixture")

    @Test func childDetachedDuringQuarantineCannotTriggerStaleCleanupOrUnblockFrame() async throws {
        let wire = FakeCDP(), events = LockedList<ScopedCDPEvent>(), entered = Counter(), resume = Counter()
        let ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [], deliver: events.append)
        let id = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let page = try await ledger.record(target("page"), attachment: "parent", as: .created, clientID: id)
        await wire.pauseNext("Runtime.runIfWaitingForDebugger", entered: entered, resume: resume)
        let attachment = CDPEvent("Target.attachedToTarget", ["targetInfo": fields(target("frame", url: "chrome-extension://fixture/", type: "iframe")), "sessionId": .string("child"), "waitingForDebugger": .bool(true)], sessionId: "parent")
        let effect = await ledger.route(attachment)
        await entered.wait(for: 1)
        _ = await ledger.route(CDPEvent("Target.detachedFromTarget", ["sessionId": .string("child")], sessionId: "parent"))
        await resume.increment(); await effect?.value
        _ = await ledger.route(CDPEvent("Page.loadEventFired", sessionId: "child"))
        #expect(events.values.isEmpty)
        await expectCode(.privilegedFrameDenied) { _ = try await ledger.send(clientID: id, tabHandle: page.tabHandle, method: "Page.captureScreenshot") }
        #expect(await wire.calls.map(\.method) == ["Runtime.runIfWaitingForDebugger"])
        _ = await ledger.route(CDPEvent("Page.frameDetached", ["frameId": .string("frame"), "reason": .string("remove")], sessionId: "parent"))
        await wire.reply("Page.getFrameTree", .success(["frameTree": .object(["frame": .object(["id": .string("page"), "loaderId": .string("loader"), "url": .string("https://example.test/"), "securityOrigin": .string("https://example.test")])])]))
        _ = try await ledger.send(clientID: id, tabHandle: page.tabHandle, method: "Page.getFrameTree")
    }

    @Test func alreadyDetachedErrorDuringDetachNeverForwardsOrDetachesParent() async throws {
        let wire = FakeCDP(), events = LockedList<ScopedCDPEvent>(), entered = Counter(), resume = Counter()
        let ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [], deliver: events.append)
        let id = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        _ = try await ledger.record(target("page"), attachment: "parent", as: .created, clientID: id)
        await wire.pauseNext("Target.detachFromTarget", entered: entered, resume: resume)
        let effect = await ledger.route(CDPEvent("Target.attachedToTarget", ["targetInfo": fields(target("frame", url: "devtools://fixture/", type: "iframe")), "sessionId": .string("child")], sessionId: "parent"))
        await entered.wait(for: 1)
        _ = await ledger.route(CDPEvent("Target.detachedFromTarget", ["sessionId": .string("child")], sessionId: "parent"))
        await wire.reply("Target.detachFromTarget", .failure(fault(.invalidRequest, "Session already detached")))
        await resume.increment(); await effect?.value
        _ = await ledger.route(CDPEvent("Page.loadEventFired", sessionId: "child")); _ = await ledger.route(CDPEvent("Page.loadEventFired", sessionId: "parent"))
        #expect(events.values.count == 1)
        #expect(await wire.calls == [WireCall(method: "Target.detachFromTarget", params: ["sessionId": .string("child")], session: "parent")])
    }

    @Test func discoveryAndConsentShareOneLiveLedgerWithIsolatedClientHandles() async throws {
        let temp = try Scratch(), discovery = try temp.discovery(), wire = FakeCDP(), events = Counter()
        let broker = ChromeConsentCoordinator(connect: { _ in wire })
        await wire.publish(target("already-open"))
        let ledger = try await TabLedger.start(discovery: discovery, coordinator: broker) { _ in Task { await events.increment() } }
        let sameLedger = try await TabLedger.start(discovery: discovery, coordinator: broker) { _ in }
        #expect(ledger === sameLedger)
        #expect(await wire.calls.filter { $0.method == "Target.getTargets" }.count == 1)
        let id = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        await expectCode(.foreignContextDenied) { _ = try await ledger.openSession(profileBinding: "Profile 1", browserContextID: "ctx") }
        await expectCode(.securityUnverified) { _ = try await ledger.openSession(profileBinding: "Not registered", browserContextID: "another") }
        await expectCode(.privilegedFrameDenied) { _ = try await ledger.borrowSharedPage(clientID: id, targetID: "already-open", approvedURL: "https://wrong.test/") }
        let borrowed = try await ledger.borrowSharedPage(clientID: id, targetID: "already-open", approvedURL: "https://example.test/")
        await wire.publish(target("created")); await wire.reply("Target.createTarget", .success(["targetId": .string("created")]))
        let created = try await ledger.createTab(clientID: id)
        #expect(borrowed.tabHandle != created.tabHandle)
        await wire.emit(CDPEvent("Page.loadEventFired", sessionId: "s:created")); await events.wait(for: 1)
        let report = await ledger.closeSession(clientID: id)
        #expect(report.closed == 1 && report.sharedReleased == 1)
        await wire.shutdown()
    }

    @Test func quarantinesPausedExtensionWithoutForwardingOrDetachingParent() async throws {
        let wire = FakeCDP(), delivered = LockedList<ScopedCDPEvent>()
        let ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [], deliver: delivered.append)
        let client = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let page = try await ledger.record(target("page"), attachment: "parent", as: .created, clientID: client)
        await wire.reply("Runtime.runIfWaitingForDebugger", .failure(fault(.invalidRequest, "Already resumed")))
        for (number, info) in [target("ext", url: "chrome-extension://fixture/login", type: "iframe"),
                               target("unknown", url: "", type: "iframe"), target("worker", type: "service_worker"),
                               target("foreign", type: "iframe", context: "other"), target("missing", type: "iframe", context: nil),
                               target("opaque", url: "about:blank", type: "iframe")].enumerated() {
            let child = "child-\(number)", paused = number.isMultiple(of: 2)
            let effect = await ledger.route(CDPEvent("Target.attachedToTarget", ["targetInfo": fields(info), "sessionId": .string(child),
                                                                                  "waitingForDebugger": .bool(paused)], sessionId: "parent"))
            _ = await ledger.route(CDPEvent("Page.loadEventFired", sessionId: child))
            await effect?.value
            let calls = await wire.calls
            #expect(calls.last == WireCall(method: "Target.detachFromTarget", params: ["sessionId": .string(child)], session: "parent"))
            #expect(calls.contains(WireCall(method: "Runtime.runIfWaitingForDebugger", params: [:], session: child)) == paused)
        }
        #expect(delivered.values.isEmpty)
        _ = try await ledger.send(clientID: client, tabHandle: page.tabHandle, method: "Page.getLayoutMetrics")
        #expect(await wire.calls.last?.session == "parent")
        _ = await ledger.route(CDPEvent("Page.loadEventFired", sessionId: "parent"))
        #expect(delivered.values.map(\.tabHandle) == [page.tabHandle])
    }

    @Test func childPrivilegeTransitionRevokesRoute() async throws {
        let wire = FakeCDP(), delivered = LockedList<ScopedCDPEvent>()
        let ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [], deliver: delivered.append)
        let client = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        _ = try await ledger.record(target("page"), attachment: "parent", as: .created, clientID: client)
        _ = await ledger.route(CDPEvent("Target.attachedToTarget", ["targetInfo": fields(target("frame", type: "iframe")), "sessionId": .string("iframe")], sessionId: "parent"))
        _ = await ledger.route(CDPEvent("Page.loadEventFired", sessionId: "iframe"))
        await ledger.route(CDPEvent("Target.targetInfoChanged", ["targetInfo": fields(target("frame", url: "devtools://internal/", type: "iframe"))]))?.value
        _ = await ledger.route(CDPEvent("Page.loadEventFired", sessionId: "iframe"))
        #expect(delivered.values.count == 1)
        #expect(await wire.calls == [WireCall(method: "Target.detachFromTarget", params: ["sessionId": .string("iframe")], session: "parent")])
    }

    @Test func deniesRootPrivilegedForeignAndCrossSessionCommandsWithoutSendingThem() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let first = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let second = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx", role: .observer)
        let page = try await ledger.record(target("page"), attachment: "parent", as: .created, clientID: first)
        let other = try await ledger.record(target("other"), attachment: "second", as: .borrowed, clientID: second)
        #expect(page.sessionGeneration != other.sessionGeneration)
        #expect(page.browserGeneration == other.browserGeneration)
        for method in ["Browser.close", "Browser.setPermission", "ServiceWorker.enable", "Extensions.getExtensions", "Target.setAutoAttach", "Target.getTargets", "Target.attachToTarget", "Target.sendMessageToTarget", "Network.getAllCookies"] {
            for handle in [nil, Optional(page.tabHandle)] {
                await expectCode(.permissionDenied) { _ = try await ledger.send(clientID: first, tabHandle: handle, method: method) }
            }
        }
        for url in ["chrome://settings", "chrome-extension://fixture/options", "devtools://devtools", "file:///tmp/secret", "javascript:noop()", "chrome://\\https://example.test"] {
            await expectCode(.privilegedFrameDenied) { _ = try await ledger.send(clientID: first, tabHandle: page.tabHandle, method: "Page.navigate", params: ["url": .string(url)]) }
        }
        for value in [JSONValue.null, .string(""), .string("foreign")] {
            await expectCode(.foreignContextDenied) { _ = try await ledger.send(clientID: first, tabHandle: nil, method: "Storage.getCookies", params: ["browserContextId": value]) }
        }
        await expectCode(.unauthorized) { _ = try await ledger.send(clientID: second, tabHandle: page.tabHandle, method: "Page.getLayoutMetrics") }
        await expectCode(.unauthorized) { _ = try await ledger.send(clientID: first, tabHandle: page.tabHandle, method: "Page.getLayoutMetrics", params: ["targetId": .string("other")]) }
        await expectCode(.permissionDenied) { _ = try await ledger.send(clientID: second, tabHandle: other.tabHandle, method: "Page.navigate", params: ["url": .string("https://example.test/")]) }
        await expectCode(.permissionDenied) { _ = try await ledger.send(clientID: first, tabHandle: page.tabHandle, method: "Storage.getCookies") }
        #expect(await wire.calls.isEmpty)
    }

    @Test func cookiesMapOnlyThroughProvenWorkerPage() async throws {
        let temp = try Scratch(), fake = FakeWorker(), wire = FakeCDP()
        let workers = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [try .init(id: "qa")]) { _ in fake }
        let lease = try await workers.start(workerID: "qa")
        let ledger = TabLedger(root: lease.profileRoot, transport: wire, initialTargetIDs: [], worker: lease)
        let id = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        await expectCode(.unauthorized) { _ = try await ledger.send(clientID: id, tabHandle: nil, method: "Storage.getCookies") }
        await expectCode(.foreignContextDenied) { _ = try await ledger.record(target("page", context: nil), attachment: "page", as: .created, clientID: id) }
        let page = try await ledger.record(target("page"), attachment: "page", as: .created, clientID: id)
        for (upstream, mapped) in [("Storage.getCookies", "Network.getAllCookies"), ("Storage.setCookies", "Network.setCookies"), ("Storage.clearCookies", "Network.clearBrowserCookies")] {
            var params: CDPFields = upstream == "Storage.setCookies" ? ["cookies": .array([])] : [:]
            let expected = params
            params["browserContextId"] = .string("other")
            await expectCode(.foreignContextDenied) { _ = try await ledger.send(clientID: id, tabHandle: page.tabHandle, method: upstream, params: params) }
            params["browserContextId"] = .string("ctx")
            _ = try await ledger.send(clientID: id, tabHandle: upstream == "Storage.getCookies" ? nil : page.tabHandle, method: upstream, params: params)
            #expect(await wire.calls.last == WireCall(method: mapped, params: expected, session: "page"))
        }
        #expect(await wire.calls.count == 3)
        await workers.stop(lease)
        await expectCode(.permissionDenied) { _ = try await ledger.send(clientID: id, tabHandle: nil, method: "Storage.getCookies") }
    }

    @Test func eofPreservesCreatedPopupBorrowedAndNavigatedScratch() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: ["shared"])
        let id = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        for (name, source) in [("page", TabProvenance.created), ("popup", .createdPopup), ("shared", .borrowed), ("blank", .untouchedInitial), ("used", .untouchedInitial)] {
            let info = target(name, url: source == .untouchedInitial ? "about:blank" : "https://example.test/")
            await wire.publish(info); _ = try await ledger.record(info, attachment: "s:" + name, as: source, clientID: id)
        }
        _ = await ledger.route(CDPEvent("Page.frameNavigated", ["frame": .object(["url": .string("https://example.test/")])], sessionId: "s:used"))
        let report = await ledger.detachSession(clientID: id)
        #expect(report.closed == 1 && report.attempted == 1 && report.sharedReleased == 1)
        let calls = await wire.calls
        #expect(calls.filter { $0.method == "Target.closeTarget" }.map(\.params) == [["targetId": .string("blank")]])
        #expect(Set(calls.filter { $0.method == "Target.detachFromTarget" }.compactMap { $0.params["sessionId"]?.stringValue }) == ["s:page", "s:popup", "s:shared", "s:used"])
        #expect(await ledger.closeSession(clientID: id) == report)
        #expect(await wire.calls == calls)
    }

    @Test func scratchCleanupRevalidatesLiveBlank() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let id = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        _ = try await ledger.record(target("scratch", url: "about:blank"), attachment: "s:scratch", as: .untouchedInitial, clientID: id)
        await wire.publish(target("scratch"))
        let report = await ledger.detachSession(clientID: id)
        #expect(report.attempted == 0 && report.scratchPreserved == 1)
        #expect(!(await wire.calls).contains { $0.method == "Target.closeTarget" })
    }

    @Test func popupsRequireBirthInContextWithLiveOpenerAndCloseIsScoped() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: ["old", "shared"])
        let id = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let second = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        _ = try await ledger.record(target("parent"), attachment: "s:parent", as: .created, clientID: id)
        let borrowed = try await ledger.record(target("shared"), attachment: "s:shared", as: .borrowed, clientID: id)
        _ = try await ledger.record(target("neighbor"), attachment: "s:neighbor", as: .created, clientID: second)
        for info in [target("old", opener: "parent"), target("late"), target("late", opener: "parent"), target("foreign", context: "other", opener: "parent"), target("orphan", opener: "missing"), target("new", opener: "parent")] {
            await wire.publish(info)
            await ledger.route(CDPEvent("Target.targetCreated", ["targetInfo": fields(info)]))?.value
        }
        #expect(await ledger.tabs(clientID: id).filter { $0.provenance == .createdPopup }.count == 1)
        await expectCode(.borrowedTabCloseDenied) { try await ledger.closeTab(clientID: id, tabHandle: borrowed.tabHandle) }
        await expectCode(.borrowedTabCloseDenied) { _ = try await ledger.send(clientID: id, tabHandle: borrowed.tabHandle, method: "Page.close") }
        let report = await ledger.closeSession(clientID: id)
        #expect(report.closed == 2 && report.attempted == 2 && report.sharedReleased == 1)
        let calls = await wire.calls
        #expect(Set(calls.filter { $0.method == "Target.closeTarget" }.compactMap { $0.params["targetId"]?.stringValue }) == ["parent", "new"])
        #expect(!calls.contains { $0.method == "Browser.close" })
        #expect(await ledger.tabs(clientID: second).count == 1)
    }

    @Test func closeReportsAmbiguousAndFailedOutcomesWithoutRetrying() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let id = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        for name in ["success", "failed", "unknown"] { _ = try await ledger.record(target(name), attachment: "s:" + name, as: .created, clientID: id) }
        async let first = ledger.closeSession(clientID: id)
        async let second = ledger.closeSession(clientID: id)
        let (report, replay) = await (first, second)
        #expect(report.attempted == 3 && report.closed == 1 && report.failed == 1 && report.unknown == 1)
        #expect(report == replay)
        #expect(await wire.calls.filter { $0.method == "Target.closeTarget" }.count == 3)
    }
}
