import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

@Suite struct PageCommandTests {
    private let root = URL(fileURLWithPath: "/offline")
    private let pageURL = "https://example.test/"

    @Test func jpegOverviewAndNativeDetailValidateFormatQualityAndScale() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let owner = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let tab = try await ledger.record(target("page"), attachment: "attached", as: .created, clientID: owner)
        await wire.reply("Page.getFrameTree", .success(tree()))
        func capture(_ fields: CDPFields) async throws { _ = try await ledger.send(clientID: owner, tabHandle: tab.tabHandle, method: "Page.captureScreenshot", params: fields) }
        func clip(_ scale: JSONValue) -> JSONValue { .object(["x": .int(0), "y": .int(0), "width": .int(1280), "height": .int(720), "scale": scale]) }
        try await capture(["format": .string("jpeg"), "quality": .int(72), "fromSurface": .bool(true), "clip": clip(.double(0.5))])
        try await capture(["format": .string("png"), "clip": clip(.int(1))])
        for invalid: CDPFields in [["format": .string("webp")], ["format": .string("png"), "quality": .int(72)], ["quality": .int(72)],
                                   ["format": .string("jpeg"), "quality": .int(0)], ["format": .string("jpeg"), "quality": .int(101)],
                                   ["format": .string("jpeg"), "quality": .double(72.5)], ["clip": clip(.double(-0.1))], ["clip": clip(.int(0))],
                                   ["clip": clip(.double(1.01))], ["format": .string("jpeg"), "captureBeyondViewport": .bool(true)], ["fromSurface": .bool(false)]] {
            await expectCode(.invalidRequest) { try await capture(invalid) }
        }
        let screenshots = await wire.calls.filter { $0.method == "Page.captureScreenshot" }
        #expect(screenshots.count == 2 && screenshots.allSatisfy { $0.session == "attached" && $0.params["captureBeyondViewport"] == .bool(false) })
        #expect(screenshots.first?.params["quality"] == .int(72) && screenshots.first?.params["clip"] == clip(.double(0.5)))
    }

    @Test func domWitnessCannotSurviveFrameChurnAndScreenshotClipIsBounded() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let owner = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let page = try await ledger.record(target("page"), attachment: "attached", as: .created, clientID: owner)
        let node: CDPFields = ["backendNodeId": .int(42)]
        await wire.reply("Page.getFrameTree", .success(tree()))
        await wire.reply("Accessibility.getFullAXTree", .success(["nodes": .array([.object(["backendDOMNodeId": .int(42)])])]))
        await wire.reply("DOM.describeNode", .success(["node": .object(node)]))
        _ = try await ledger.send(clientID: owner, tabHandle: page.tabHandle, method: "Accessibility.getFullAXTree")
        _ = try await ledger.send(clientID: owner, tabHandle: page.tabHandle, method: "DOM.describeNode", params: node)
        let call = try #require(await wire.calls.first { $0.method == "DOM.describeNode" })
        #expect(call.params["depth"] == .int(0) && call.params["pierce"] == .bool(false))
        _ = await ledger.route(CDPEvent("Page.frameAttached", ["frameId": .string("iframe")], sessionId: "attached"))
        _ = await ledger.route(CDPEvent("Page.frameDetached", ["frameId": .string("iframe"), "reason": .string("remove")], sessionId: "attached"))
        await expectCode(.staleRef) { _ = try await ledger.send(clientID: owner, tabHandle: page.tabHandle, method: "DOM.focus", params: node) }
        let clip: CDPFields = ["x": .int(0), "y": .int(0), "width": .int(16384), "height": .int(16384), "scale": .int(1)]
        await expectCode(.invalidRequest) { _ = try await ledger.send(clientID: owner, tabHandle: page.tabHandle, method: "Page.captureScreenshot", params: ["clip": .object(clip)]) }
        #expect(await wire.calls.allSatisfy { !["DOM.focus", "Page.captureScreenshot"].contains($0.method) })
    }

    private func tree(child: Bool = false, url: String = "https://example.test/") -> CDPFields {
        var tree: CDPFields = ["frame": .object(["id": .string("page"), "loaderId": .string("loader"), "url": .string(url), "securityOrigin": .string("https://example.test")])]
        if child { tree["childFrames"] = .array([.object(["frame": .object(["url": .string("chrome-extension://hidden/")])])]) }
        return ["frameTree": .object(tree)]
    }

    private func context(_ ledger: TabLedger, frame: String = "page", type: String = "default") async {
        _ = await ledger.route(CDPEvent("Runtime.executionContextCreated", ["context": .object([
            "id": .int(12), "uniqueId": .string("verified-world"), "origin": .string("https://example.test"),
            "auxData": .object(["frameId": .string(frame), "type": .string(type), "isDefault": .bool(type == "default")])
        ])], sessionId: "attached"))
    }

    @Test func ownedPageActionsUseOnlyItsAttachedSessionAndVerifiedMainWorld() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let client = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let handle = try await ledger.record(target("page"), attachment: "attached", as: .created, clientID: client).tabHandle
        await wire.reply("Page.getFrameTree", .success(tree()))
        await wire.reply("Accessibility.getFullAXTree", .success(["nodes": .array([.object(["frameId": .string("page"), "backendDOMNodeId": .int(42)])])]))
        await wire.reply("DOM.resolveNode", .success(["object": .object(["subtype": .string("node"), "objectId": .string("known")])]))
        for method in ["Runtime.evaluate", "Runtime.callFunctionOn"] { await wire.reply(method, .success(["result": .object(["type": .string("number"), "value": .int(42)])])) }
        await context(ledger)
        let cases: [(String, CDPFields)] = [
            ("Input.dispatchMouseEvent", ["type": .string("mousePressed"), "x": .int(1), "y": .int(2), "button": .string("left")]),
            ("Input.insertText", ["text": .string("test")]), ("Input.dispatchKeyEvent", ["type": .string("keyDown"), "key": .string("Enter")]),
            ("Page.captureScreenshot", [:]), ("Accessibility.getFullAXTree", [:]), ("DOM.resolveNode", ["backendNodeId": .int(42)]),
            ("Runtime.evaluate", ["expression": .string("6 * 7")]), ("Runtime.callFunctionOn", ["functionDeclaration": .string("function(){return 42}"), "objectId": .string("known")]),
            ("Runtime.releaseObject", ["objectId": .string("known")])
        ]
        for (method, fields) in cases { _ = try await ledger.send(clientID: client, tabHandle: handle, method: method, params: fields, expectedLoaderID: "loader") }
        let calls = await wire.calls
        #expect(calls.allSatisfy { $0.session == "attached" })
        #expect(calls.filter { $0.method != "Page.getFrameTree" }.map(\.method) == cases.map(\.0))
        let eval = try #require(calls.first { $0.method == "Runtime.evaluate" })
        #expect(eval.params["uniqueContextId"] == .string("verified-world"))
        #expect(eval.params["userGesture"] == .bool(false) && eval.params["returnByValue"] == .bool(true))
        #expect(calls.first { $0.method == "DOM.resolveNode" }?.params["executionContextId"] == .int(12))
        let call = try #require(calls.first { $0.method == "Runtime.callFunctionOn" })
        #expect(call.params["objectId"] == nil && call.params["uniqueContextId"] == .string("verified-world"))
        #expect(call.params["arguments"]?.arrayValue?.first == .object(["objectId": .string("known")]))
        await expectCode(.staleRef) { _ = try await ledger.send(clientID: client, tabHandle: handle, method: "Runtime.releaseObject", params: ["objectId": .string("known")]) }
    }

    @Test func borrowedObserverAndForeignSessionsCannotDispatchOrSelectAnotherRealm() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let owner = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let observer = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx", role: .observer)
        let owned = try await ledger.record(target("page"), attachment: "attached", as: .createdPopup, clientID: owner).tabHandle
        let borrowed = try await ledger.record(target("shared"), attachment: "shared", as: .borrowed, clientID: owner).tabHandle
        let observed = try await ledger.record(target("observe"), attachment: "observe", as: .borrowed, clientID: observer).tabHandle
        for method in ["Runtime.evaluate", "Runtime.callFunctionOn", "Runtime.releaseObject"] {
            await expectCode(.permissionDenied) { _ = try await ledger.send(clientID: owner, tabHandle: borrowed, method: method) }
        }
        for method in ["Page.bringToFront", "Target.activateTarget", "ServiceWorker.startWorker", "Extensions.loadUnpacked", "Target.setAutoAttach", "Target.getTargets", "Target.getBrowserContexts", "Browser.close"] {
            for handle in [nil, Optional(owned)] { await expectCode(.permissionDenied) { _ = try await ledger.send(clientID: owner, tabHandle: handle, method: method) } }
        }
        await expectCode(.unauthorized) { _ = try await ledger.send(clientID: observer, tabHandle: owned, method: "Input.insertText", params: ["text": .string("no")]) }
        await expectCode(.permissionDenied) { _ = try await ledger.send(clientID: observer, tabHandle: observed, method: "Input.insertText", params: ["text": .string("no")]) }
        let smuggled: [(String, CDPFields)] = [("Runtime.evaluate", ["expression": .string("42"), "contextId": .int(2)]),
            ("Runtime.callFunctionOn", ["functionDeclaration": .string("function(){}"), "arguments": .array([.object(["objectId": .string("foreign")])])]),
            ("Page.reload", ["scriptToEvaluateOnLoad": .string("42")]), ("Input.insertText", ["sessionId": .string("foreign"), "text": .string("no")]),
            ("DOM.resolveNode", ["backendNodeId": .int(42), "executionContextId": .int(2)]),
            ("Input.dispatchKeyEvent", ["type": .string("keyDown"), "key": .string("Enter"), "commands": .array([.string("Paste")])])]
        for (method, fields) in smuggled { await expectCode(.invalidRequest) { _ = try await ledger.send(clientID: owner, tabHandle: owned, method: method, params: fields) } }
        #expect(await wire.calls.isEmpty)
    }

    @Test func protectedFramesStaleNodesAndUnprovenRealmsFailClosed() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let owner = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let page = try await ledger.record(target("page"), attachment: "attached", as: .created, clientID: owner).tabHandle
        await wire.reply("Page.getFrameTree", .success(tree()))
        for (frame, type) in [("child", "default"), ("page", "isolated")] { await context(ledger, frame: frame, type: type) }
        await expectCode(.securityUnverified) { _ = try await ledger.send(clientID: owner, tabHandle: page, method: "Runtime.evaluate", params: ["expression": .string("42")]) }
        await expectCode(.staleRef) { _ = try await ledger.send(clientID: owner, tabHandle: page, method: "DOM.focus", params: ["backendNodeId": .int(42)]) }
        await expectCode(.staleRef) { _ = try await ledger.send(clientID: owner, tabHandle: page, method: "Input.insertText", params: ["text": .string("no")], expectedLoaderID: "old") }
        for snapshot in [tree(child: true), tree(url: "devtools://protected/"), [:]] {
            await wire.reply("Page.getFrameTree", .success(snapshot))
            await expectCode(.privilegedFrameDenied) { _ = try await ledger.send(clientID: owner, tabHandle: page, method: "Page.captureScreenshot") }
        }
        await wire.reply("Page.getFrameTree", .success(tree()))
        let protected = target("private", url: "chrome-extension://hidden/", type: "iframe")
        await ledger.route(CDPEvent("Target.attachedToTarget", ["targetInfo": fields(protected), "sessionId": .string("child")], sessionId: "attached"))?.value
        await expectCode(.privilegedFrameDenied) { _ = try await ledger.send(clientID: owner, tabHandle: page, method: "Input.insertText", params: ["text": .string("no")]) }
        #expect(await wire.calls.allSatisfy { ["Page.getFrameTree", "Target.detachFromTarget"].contains($0.method) })
    }

    @Test func historyRequiresAnOrdinaryLiveEntry() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let owner = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let page = try await ledger.record(target("page"), attachment: "attached", as: .created, clientID: owner).tabHandle
        await wire.reply("Page.getFrameTree", .success(tree()))
        for url in ["chrome://settings", "about:blank", pageURL] {
            await wire.reply("Page.getNavigationHistory", .success(["entries": .array([.object(["url": .string(url), "id": .int(17)])])]))
            if url == pageURL { _ = try await ledger.send(clientID: owner, tabHandle: page, method: "Page.navigateToHistoryEntry", params: ["entryId": .int(17)]) }
            else { await expectCode(.privilegedFrameDenied) { _ = try await ledger.send(clientID: owner, tabHandle: page, method: "Page.navigateToHistoryEntry", params: ["entryId": .int(17)]) } }
        }
        #expect(await wire.calls.filter { $0.method == "Page.navigateToHistoryEntry" }.count == 1)
    }

    @Test func documentChangeDuringInputReturnsUnknownWithoutReplay() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let owner = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let page = try await ledger.record(target("page"), attachment: "attached", as: .created, clientID: owner).tabHandle
        let entered = Counter(), resume = Counter()
        await wire.reply("Page.getFrameTree", .success(tree()))
        await wire.pauseNext("Input.insertText", entered: entered, resume: resume)
        let write = Task { try await ledger.send(clientID: owner, tabHandle: page, method: "Input.insertText", params: ["text": .string("once")], expectedLoaderID: "loader") }
        await entered.wait(for: 1)
        _ = await ledger.route(CDPEvent("Page.frameNavigated", ["frame": .object(["url": .string(pageURL)])], sessionId: "attached"))
        await resume.increment()
        await expectCode(.outcomeUnknown) { _ = try await write.value }
        #expect(await wire.calls.filter { $0.method == "Input.insertText" }.count == 1)
    }

    @Test func loaderGuardAllowsNavigationFromBlankButRejectsAStaleCaller() async throws {
        let wire = FakeCDP(), ledger = TabLedger(root: root, transport: wire, initialTargetIDs: [])
        let owner = try await ledger.openSession(profileBinding: "Default", browserContextID: "ctx")
        let page = try await ledger.record(target("page", url: "about:blank"), attachment: "attached", as: .untouchedInitial, clientID: owner).tabHandle
        let frame: CDPFields = ["id": .string("page"), "loaderId": .string("blank-loader"), "url": .string("about:blank"), "securityOrigin": .string("://")]
        await wire.reply("Page.getFrameTree", .success(["frameTree": .object(["frame": .object(frame)])]))
        let params: CDPFields = ["url": .string(pageURL)]
        await expectCode(.staleRef) { _ = try await ledger.send(clientID: owner, tabHandle: page, method: "Page.navigate", params: params, expectedLoaderID: "stale") }
        #expect(await ledger.tabs(clientID: owner).first?.provenance == .untouchedInitial)
        _ = try await ledger.send(clientID: owner, tabHandle: page, method: "Page.navigate", params: params, expectedLoaderID: "blank-loader")
        #expect(await ledger.tabs(clientID: owner).first?.provenance == .created)
        #expect(await wire.calls.filter { $0.method == "Page.navigate" }.count == 1)
    }
}
