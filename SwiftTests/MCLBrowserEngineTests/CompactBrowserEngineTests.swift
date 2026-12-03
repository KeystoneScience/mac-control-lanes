import Foundation
import CoreGraphics
import CryptoKit
import ImageIO
import MCLContracts
import MCLBrowserEngine
import Testing

@Suite struct CompactBrowserEngineTests {
    @Test func leanOverviewNativeDetailAndForcedViewport() async throws {
        let fixture = BrowserFixture(), ref = try #require(await fixture.fields().first)
        #expect(BrowserCaptureIntent.overview.scale(forLongEdge: 1280) == 0.5 && BrowserCaptureIntent.overview.quality == 72)
        #expect(BrowserCaptureIntent.detail.scale(forLongEdge: 1280) == 1 && BrowserCaptureIntent.detail.format == "png")
        let viewport = RectValue(x: 10, y: 20, width: 100, height: 50)
        #expect(BrowserCaptureIntent.detail.clip(element: .init(x: 8, y: 24, width: 24, height: 15), viewport: viewport) == .init(x: 10, y: 20, width: 30, height: 27))
        #expect(BrowserCaptureIntent.detail.clip(element: .init(x: 4, y: 5, width: 2, height: 2), viewport: viewport) == nil)
        let bitmap = try #require(CGContext(data: nil, width: 1280, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(bitmap.makeImage()), bytes = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil); try #require(CGImageDestinationFinalize(writer))
        await fixture.backend.setRaster(.init(png: bytes as Data, width: 1280, height: 200, pixelSHA256: SHA256.hash(data: Data())))
        let overview = await fixture.call("browser_screenshot")
        guard case let .image(base64, mime) = overview.content.last else { Issue.record("missing overview"); return }
        let encoded = try #require(Data(base64Encoded: base64)), source = try #require(CGImageSourceCreateWithData(encoded as CFData, nil))
        let thumbnail = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(mime == "image/jpeg" && thumbnail.width == 640 && thumbnail.height == 100)
        #expect(await fixture.call("browser_screenshot").structuredContent?["same_image"] == .bool(true))
        for args: Fields in [["ref": ref], ["force": .bool(true)]] {
            #expect(await fixture.call("browser_screenshot", args).content.last == .image(dataBase64: (bytes as Data).base64EncodedString(), mimeType: "image/png"))
        }
        await fixture.backend.setRaster(.init(png: Data(count: MCLConstants.maxInlineImageBytes + 1), width: 20, height: 15, pixelSHA256: SHA256.hash(data: Data())))
        #expect(await fixture.call("browser_screenshot", ["force": .bool(true)]).structuredContent?["error"] == .string("unsupported"))
    }

    @Test func malformedLimitsDepthCursorsAndCancelledOrMalformedWrites() async throws {
        let fixture = BrowserFixture()
        let args: Fields = ["role": .string("checkbox"), "limit": .int(1)]
        let cursor = try #require(await fixture.call("browser_find", args).structuredContent?["cursor"])
        #expect(await fixture.call("browser_find", args.merging(["cursor": cursor, "depth": .int(0)]) { _, new in new }).structuredContent?["error"] == .string("stale_ref"))
        #expect(await fixture.call("browser_snapshot", ["depth": .int(0)]).structuredContent?["complete"] == .bool(false))
        #expect(await fixture.call("browser_find", ["role": .string("checkbox"), "limit": .bool(true)]).isError)
        #expect(await fixture.call("browser_evaluate", ["expression": .string("1"), "timeout_ms": .string("bad")]).isError)
        #expect(await fixture.backend.evalCount == 0)
        let ref = try #require(await fixture.fields().first)
        let scoped = await fixture.call("browser_find", ["within": ref, "role": .string("textbox")])
        let matches = try #require(scoped.structuredContent?["matches"]?.arrayValue)
        #expect(matches.count == 1 && matches[0]["ref"] == ref && matches[0]["ancestor"] == nil)
        let malformed: Fields = ["action": .string("fill_form"), "fields": .array([.object(["ref": ref, "action": .bool(false), "value": .string("test")])])]
        #expect(await fixture.call("browser_act", malformed).isError)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await fixture.call("browser_act", ["ref": ref, "action": .string("click")])
        }.value
        #expect(cancelled.structuredContent?["error"] == .string("cancelled"))
        #expect(await fixture.backend.writes.isEmpty)
    }

    @Test func partialCloseDistinguishesTabReleaseAndDetachWithoutReplay() async {
        let fixture = BrowserFixture()
        _ = await fixture.call("browser_tabs", ["action": .string("new")])
        await fixture.backend.setTeardownErrors(["private-created", "private-borrowed", "detach"])
        let result = await fixture.call("browser_close")
        #expect(result.isError && result.structuredContent == .object(["attempted": .int(2), "closed": .int(1), "failed": .int(3), "sharedReleased": .int(0), "releaseFailures": .int(1), "detachFailures": .int(1)]))
        #expect(await fixture.call("browser_close").structuredContent?["attempted"] == .int(0))
        #expect(await fixture.backend.closed.count == 2)
    }

    @Test func tabsAreOpaqueLogicalAndProvenanceChecked() async throws {
        let fixture = BrowserFixture()
        let listed = try #require(await fixture.call("browser_tabs", ["action": .string("list")]).structuredContent?["tabs"]?.arrayValue)
        #expect(listed.count == 2)
        let borrowed = try #require(listed[1]["tab"]), created = try #require(listed[0]["tab"])
        #expect(created != .string("private-created"))
        let selected = await fixture.call("browser_tabs", ["action": .string("select"), "tab": borrowed])
        #expect(selected.structuredContent?["selected"] == borrowed)
        let evaluated = await fixture.call("browser_evaluate", ["expression": .string("6*7")])
        #expect(evaluated.structuredContent?["value"] == .int(42))
        #expect(await fixture.backend.evalCount == 1)
        let refusal = await fixture.call("browser_tabs", ["action": .string("close"), "tab": borrowed])
        #expect(refusal.isError && refusal.content == [.text("borrowed_tab_close_denied")])
        #expect(refusal.structuredContent?["error"] == .string("borrowed_tab_close_denied"))
        let added = try #require(await fixture.call("browser_tabs", ["action": .string("new"), "url": .string("https://example.test/")]).structuredContent?["tab"])
        #expect(await fixture.call("browser_tabs", ["action": .string("close"), "tab": added]).structuredContent?["closed"] == added)
        let closed = await fixture.call("browser_close")
        #expect(closed.structuredContent == .object(["attempted": .int(1), "closed": .int(1), "failed": .int(0), "sharedReleased": .int(1)]))
        #expect(await fixture.backend.detached)
        #expect(await fixture.backend.released == ["private-borrowed"])
        #expect(await fixture.call("browser_close").structuredContent?["attempted"] == .int(0))
    }

    @Test func implicitDisconnectPreservesCreatedTabs() async {
        let fixture = BrowserFixture()
        _ = await fixture.call("browser_tabs")
        let result = await fixture.engine.closeSession(clientID: "test", explicit: false)
        #expect(result.structuredContent?["closed"] == .int(0)); #expect(await fixture.backend.closed.isEmpty)
    }

    @Test func navigationPolicyAndOutcomes() async {
        let fixture = BrowserFixture()
        for url in ["chrome://settings", "file:///x", "chrome-extension://id/page", "https://user:password@example.test/"] {
            #expect(!(await fixture.call("browser_navigate", ["url": .string(url)]).isError))
            #expect(!(await fixture.call("browser_tabs", ["action": .string("new"), "url": .string(url)]).isError))
        }
        for url in ["", "not-a-url", "https://example.test/\u{0000}"] {
            #expect(await fixture.call("browser_navigate", ["url": .string(url)]).isError)
            #expect(await fixture.call("browser_tabs", ["action": .string("new"), "url": .string(url)]).isError)
        }
        for (outcome, action) in [(BrowserNavigationOutcome.committed, "reload"), (.failed, "back"), (.timedOut, "forward"), (.sameDocument, "reload")] {
            await fixture.backend.navigation(outcome)
            let result = await fixture.call("browser_navigate", ["action": .string(action)])
            #expect(result.structuredContent?["status"] == .string(outcome.rawValue))
            #expect(result.isError == (outcome == .failed || outcome == .timedOut))
        }
    }

    @Test func scopedProjectionPaginationAndSearch() async throws {
        let fixture = BrowserFixture()
        let first = await fixture.call("browser_snapshot")
        #expect(first.structuredContent?["text"] == .string("60 checkboxes"))
        let full = await fixture.projector.latest
        #expect(full.count == 72); #expect(full[1].secure)
        let receipt = try #require(first.structuredContent?["receipt"]), cursor = try #require(first.structuredContent?["cursor"])
        #expect(await fixture.call("browser_snapshot", ["since": receipt]).structuredContent?["mode"] == .string("same"))
        #expect(await fixture.call("browser_snapshot", ["cursor": cursor]).structuredContent?["text"] == .string("8 nodes"))
        #expect(await fixture.call("browser_snapshot", ["depth": .int(0), "cursor": cursor]).isError)
        #expect(await fixture.call("browser_snapshot", ["root": .string(full[1].ref)]).structuredContent?["text"] == .string("1 nodes"))
        let find = await fixture.call("browser_find", ["role": .string("checkbox"), "root": .string(full[0].ref)])
        let matches = try #require(find.structuredContent?["matches"]?.arrayValue)
        #expect(matches.count == 8 && matches[0]["ancestor"] == .string("Billing"))
        #expect(await fixture.projector.lastLimit == 8)
        let next = try #require(find.structuredContent?["cursor"])
        let page = await fixture.call("browser_find", ["role": .string("checkbox"), "root": .string(full[0].ref), "cursor": next])
        #expect(page.structuredContent?["matches"]?.arrayValue?.first != matches.first)
        #expect(await fixture.call("browser_find", ["role": .string("button"), "cursor": next]).isError)
        #expect(await fixture.call("browser_find", ["role": .string("checkbox"), "root": .string(full[1].ref)]).structuredContent?["matches"] == .array([]))
    }

    @Test func staleRefsCannotCrossTabFrameOrNavigation() async throws {
        let fixture = BrowserFixture(), refs = await fixture.fields()
        let ref = try #require(refs.first), tabs = try #require(await fixture.call("browser_tabs").structuredContent?["tabs"]?.arrayValue)
        let wrongTab = try #require(tabs[1]["tab"])
        #expect(await fixture.call("browser_act", ["action": .string("click"), "ref": ref, "tab": wrongTab]).structuredContent?["error"] == .string("stale_ref"))
        await fixture.backend.changeFrame()
        #expect(await fixture.call("browser_screenshot", ["ref": ref]).structuredContent?["error"] == .string("stale_ref"))
        let fresh = try #require(await fixture.fields().first)
        #expect(ref != fresh)
        #expect(await fixture.call("browser_navigate", ["url": .string("https://example.test/new")]).structuredContent?["status"] == .string("committed"))
        #expect(await fixture.call("browser_act", ["action": .string("hover"), "ref": fresh]).structuredContent?["error"] == .string("stale_ref"))
        #expect(await fixture.backend.writes.isEmpty)
    }

    @Test func allActionKindsAndValueOnlyEvaluation() async throws {
        let fixture = BrowserFixture(), ref = try #require(await fixture.fields().first)
        let actions: [Fields] = [["action": .string("click")], ["action": .string("hover")], ["action": .string("type"), "text": .string("private-input")], ["action": .string("press"), "key": .string("ArrowLeft")], ["action": .string("select"), "value": .string("blue")], ["action": .string("check"), "checked": .bool(false)]]
        for action in actions {
            let result = await fixture.call("browser_act", action.merging(["ref": ref]) { _, value in value })
            #expect(result.structuredContent?["status"] == .string("ok")); #expect(!String(describing: result).contains("private-input"))
        }
        #expect(await fixture.backend.writes.count == actions.count)
        #expect(await fixture.call("browser_evaluate", ["expression": .string("6*7")]).structuredContent?["value"] == .int(42))
        #expect(await fixture.call("browser_evaluate", ["expression": .string("huge")]).isError)
        #expect(await fixture.call("browser_evaluate", ["expression": .string("slow"), "timeout_ms": .int(15)]).structuredContent?["error"] == .string("timeout"))
    }

    @Test(arguments: ["ok", "failed", "unknown", "navigation", "preflight", "submit"]) func tenFieldFormStopsWithPerFieldReceipts(mode: String) async throws {
        let fixture = BrowserFixture(), refs = await fixture.fields()
        #expect(refs.count == 10)
        var rows: [JSONValue] = refs.map { .object(["ref": $0, "value": .string("do-not-echo")]) }
        switch mode {
        case "failed": await fixture.backend.simulate(fail: 4)
        case "unknown": await fixture.backend.simulate(unknown: 4)
        case "navigation": await fixture.backend.simulate(navigate: 4)
        case "preflight": await fixture.backend.simulate(stale: 11)
        case "submit": rows[9] = .object(["action": .string("press"), "key": .string("Enter"), "ref": refs[9]])
        default: break
        }
        let result = await fixture.call("browser_act", ["action": .string("fill_form"), "fields": .array(rows)])
        let receipts = try #require(result.structuredContent?["fields"]?.arrayValue)
        #expect(receipts.compactMap { $0["index"] } == refs.indices.map { .int(Int64($0)) })
        let outcomes = receipts.compactMap { $0["status"]?.stringValue }
        #expect(!String(describing: result).contains("do-not-echo"))
        switch mode {
        case "ok": #expect(outcomes == Array(repeating: "ok", count: 10)); #expect(await fixture.backend.writes.count == 10)
        case "preflight", "submit": #expect(outcomes == Array(repeating: "not_attempted", count: 9) + ["failed"]); #expect(await fixture.backend.writes.isEmpty)
        default:
            #expect(outcomes == ["ok", "ok", "ok", mode == "navigation" ? "ok" : mode] + Array(repeating: "not_attempted", count: 6))
            #expect(await fixture.backend.writes.count == 4)
            #expect(Array(await fixture.backend.validated.prefix(10)) == Array(2...11))
        }
    }

    @Test func viewportAndRefClipShareDedupButNotPayloadText() async throws {
        let fixture = BrowserFixture(), ref = try #require(await fixture.fields().first)
        let first = await fixture.call("browser_screenshot"), second = await fixture.call("browser_screenshot", ["ref": ref])
        let imageID = try #require(first.structuredContent?["image"]?.stringValue)
        let sample = Data([0x89, 0x50, 0x4e, 0x47, 1]).base64EncodedString()
        #expect(first.content == [.text("image"), .image(dataBase64: sample, mimeType: "image/png")])
        #expect(first.structuredContent == .object(["image": .string(imageID)]))
        #expect(second.content == [.text("same_image \(imageID)")])
        #expect(second.structuredContent == .object(["same_image": .bool(true), "image": .string(imageID)]))
        let clips = await fixture.backend.captures
        #expect(clips.count == 2 && clips[0] == nil && clips[1]?.backendDOMNodeID == 2)
        #expect(await fixture.call("browser_screenshot", ["force": .bool(true)]).content.count == 2)
    }
}
