import CoreGraphics
import Foundation
import ImageIO
import MCLBrowserEngine
import MCLContracts
import MCLSemantics
import Testing
@testable import MCLBrowserCDP

extension MacControlLanesAppTestsIntegration {
    @Test func optInStagingWorkerIsLazyAndDoesNotSelectPersonalProfiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let unconfigured = try BrowserLaneBindings.load(directory: directory)
        #expect(throws: MCLError.self) { try unconfigured.workerID(for: "worker:qa") }
        #expect(throws: MCLError.self) { try BrowserLaneBindings.load(directory: directory, stagingWorker: "../qa") }
        let config = try BrowserLaneBindings.load(directory: directory, stagingWorker: "qa")
        for lane in ["worker:qa", "chrome-headless-qa", "chrome-headless"] { #expect(try config.workerID(for: lane) == "qa") }
        for lane in ["worker:other", "profile:qa", "chrome-qa", "unified"] { #expect(throws: MCLError.self) { try config.workerID(for: lane) } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("workers").path).isEmpty)
    }

    @Test func workerBrowserProtocolThroughGuardedCDP() async throws {
        let wire = WorkerFixtureTransport()
        let (engine, context, ref) = try await wire.openEditor()
        func call(_ name: String, _ args: CDPFields = [:]) async -> MCPCallResult {
            await engine.handleBrowserTool(name: name, arguments: args, context: context)
        }
        let click = ["action": JSONValue.string("click"), "ref": ref]
        #expect(await call("browser_act", click).structuredContent?["status"] == .string("ok"))
        #expect(await call("browser_act", ["action": .string("type"), "ref": ref, "text": .string("hello")]).structuredContent?["status"] == .string("ok"))
        let fill = await call("browser_act", ["action": .string("fill_form"), "fields": .array([.object(["ref": ref, "type": .string("textbox"), "value": .string("world")])])])
        #expect(!fill.isError, "\(fill)")
        let key = await call("browser_act", ["action": .string("press"), "ref": ref, "key": .string("Enter")])
        #expect(key.structuredContent?["status"] == .string("unknown"))
        let image = await call("browser_screenshot", ["force": .bool(true)])
        #expect(!image.isError, "\(image)")
        await wire.obscure()
        #expect(await call("browser_act", click).structuredContent?["status"] == .string("failed"))
        #expect(await call("browser_close").structuredContent?["closed"] == .int(1))
        #expect(await wire.operations == ["scroll", "box", "mousePressed", "mouseReleased", "focus", "insert:hello", "focus", "insert:world", "focus", "keyDown", "keyUp", "screenshot", "scroll", "box", "close"])
    }

    @Test func screenshotIntentsReachGuardedTransportBeforeInlineBudget() async throws {
        let wire = WorkerFixtureTransport()
        let (engine, context, ref) = try await wire.openEditor()
        func capture(_ args: CDPFields = [:]) async -> MCPCallResult {
            await engine.handleBrowserTool(name: "browser_screenshot", arguments: args, context: context)
        }
        let overview = await capture()
        guard case let .image(encoded, mime)? = overview.content.last else { Issue.record("Missing overview: \(overview)"); return }
        let jpeg = try #require(Data(base64Encoded: encoded))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(mime == "image/jpeg" && jpeg.starts(with: [0xff, 0xd8]) && decoded.width == 640 && decoded.height == 160)
        let detail = await capture(["ref": ref]), native = await capture(["force": .bool(true)])
        for result in [detail, native] {
            guard case let .image(_, mime)? = result.content.last else { Issue.record("Missing PNG: \(result)"); return }
            #expect(mime == "image/png")
        }
        let params = await wire.captures
        try #require(params.count == 3)
        #expect(params.allSatisfy { $0["captureBeyondViewport"] == .bool(false) && $0["fromSurface"] == .bool(true) })
        #expect(params[0]["quality"] == .int(72) && params[0]["format"] == .string("jpeg"))
        #expect(params[0]["clip"] == .object(["x": .double(25), "y": .double(40), "width": .double(1280), "height": .double(320), "scale": .double(0.5)]))
        #expect(params[1]["clip"] == .object(["x": .double(25), "y": .double(40), "width": .double(38), "height": .double(28), "scale": .double(1)]))
        #expect(params[1]["quality"] == nil && params[2]["quality"] == nil && params[2]["clip"] == nil)
        await wire.setCaptureFault(.wrongFormat)
        #expect(await capture().isError)
        await wire.setCaptureFault(.oversized)
        #expect(await capture().structuredContent?["error"] == .string("unsupported"))
        _ = await engine.handleBrowserTool(name: "browser_close", arguments: [:], context: context)
    }

    @Test func retinaOverviewRefitsOverBudgetJPEGWithoutChangingDeviceMetrics() async throws {
        let wire = WorkerFixtureTransport(deviceScale: 2)
        let (engine, context, _) = try await wire.openEditor()
        let result = await engine.handleBrowserTool(name: "browser_screenshot", arguments: [:], context: context)
        guard case let .image(encoded, mime)? = result.content.last else { Issue.record("Missing Retina overview: \(result)"); return }
        let jpeg = try #require(Data(base64Encoded: encoded)), source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 640 && image.height == 160 && mime == "image/jpeg" && jpeg.count < MCLConstants.maxInlineImageBytes)
        #expect(await wire.captures.map { $0["clip"]?["scale"]?.doubleValue } == [0.5, 0.25])
        _ = await engine.handleBrowserTool(name: "browser_close", arguments: [:], context: context)
    }
}

private actor WorkerFixtureTransport: CDPTransportProtocol {
    nonisolated let events = AsyncStream<CDPEvent> { $0.finish() }
    nonisolated let origin = "https://fixture.invalid", url = "https://fixture.invalid/fixture"
    private(set) var operations: [String] = []
    private(set) var captures: [CDPFields] = []
    enum CaptureFault { case wrongFormat, oversized }
    private var captureFault: CaptureFault?
    private let deviceScale: Double
    init(deviceScale: Double = 1) { self.deviceScale = deviceScale }
    func setCaptureFault(_ fault: CaptureFault) { captureFault = fault }
    private var pageURL = "about:blank", readsToCommit = 0, hit = true
    var target: JSONValue { .object(["targetId": .string("page"), "type": .string("page"), "url": .string(pageURL), "browserContextId": .string("isolated")]) }
    func obscure() { hit = false }
    func shutdown() {}

    func openEditor() async throws -> (CompactBrowserEngine, SessionContext, JSONValue) {
        let ledger = TabLedger(root: URL(fileURLWithPath: "/nonexistent"), transport: self, initialTargetIDs: [])
        let client = try await ledger.openSession(profileBinding: "Default", browserContextID: "isolated")
        let adapter = CDPBrowserBackendAdapter(ledger: ledger, client: client, isolatedWorker: true, stop: {})
        let engine = CompactBrowserEngine(projector: SemanticEngine()) { _ in adapter }
        let context = SessionContext(clientID: "fixture", laneID: "worker:fixture", laneKind: .chromeHeadless)
        func call(_ name: String, _ args: CDPFields = [:]) async -> MCPCallResult {
            await engine.handleBrowserTool(name: name, arguments: args, context: context)
        }
        try #require(!(await call("browser_tabs", ["action": .string("new")])).isError)
        try #require(await call("browser_navigate", ["url": .string(url)]).structuredContent?["status"] == .string("committed"))
        await ledger.route(.init("Target.targetInfoChanged", ["targetInfo": target]))
        await ledger.route(.init("Runtime.executionContextCreated", ["context": .object(["id": .int(1), "uniqueId": .string("main"), "origin": .string(origin),
            "auxData": .object(["type": .string("default"), "isDefault": .bool(true), "frameId": .string("page")])])], sessionId: "session"))
        try #require(!(await call("browser_snapshot")).isError)
        let found = await call("browser_find", ["text": .string("Editor")])
        return (engine, context, try #require(found.structuredContent?["matches"]?.arrayValue?.first?["ref"]))
    }

    private func capture(_ params: CDPFields) throws -> CDPFields {
        operations.append("screenshot"); captures.append(params)
        if captureFault == .oversized { return ["data": .string(Data(repeating: 0, count: MCLConstants.maxInlineImageBytes + 1).base64EncodedString())] }
        let clip = params["clip"], scale = (clip?["scale"]?.doubleValue ?? 1) * deviceScale
        let width = Int((clip?["width"]?.doubleValue ?? 1280) * scale), height = Int((clip?["height"]?.doubleValue ?? 320) * scale)
        let bitmap = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(bitmap.makeImage()), bytes = NSMutableData()
        let format = params["format"] == .string("jpeg") && captureFault != .wrongFormat ? "public.jpeg" : "public.png"
        let writer = try #require(CGImageDestinationCreateWithData(bytes, format as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil); try #require(CGImageDestinationFinalize(writer))
        var encoded = bytes as Data
        if deviceScale == 2, width > 640, format == "public.jpeg" { encoded.append(Data(repeating: 0, count: MCLConstants.maxInlineImageBytes)) }
        return ["data": .string(encoded.base64EncodedString())]
    }

    func send(_ method: String, params: CDPFields, sessionId: String?) async throws -> CDPFields {
        switch method {
        case "Target.createTarget": return ["targetId": .string("page")]
        case "Target.getTargetInfo": return ["targetInfo": target]
        case "Target.attachToTarget": return ["sessionId": .string("session")]
        case "Target.closeTarget": operations.append("close"); return ["success": .bool(true)]
        case "Target.setAutoAttach", "Target.detachFromTarget", "Page.enable", "Runtime.enable", "Runtime.releaseObject": return [:]
        case "Page.getFrameTree":
            if readsToCommit > 0 { readsToCommit -= 1; if readsToCommit == 0 { pageURL = url } }
            return ["frameTree": .object(["frame": .object(["id": .string("page"), "loaderId": .string(pageURL == url ? "new" : "blank"),
                "url": .string(pageURL), "securityOrigin": .string(pageURL == url ? origin : "://")])])]
        case "Page.navigate": readsToCommit = 2; return ["frameId": .string("page"), "loaderId": .string("new")]
        case "Accessibility.getFullAXTree": return ["nodes": .array([.object(["nodeId": .string("1"), "backendDOMNodeId": .int(9),
            "role": .object(["value": .string("textbox")]), "name": .object(["value": .string("Editor")])])])]
        case "DOM.describeNode": return ["node": .object(["backendNodeId": .int(9), "nodeType": .int(1), "localName": .string("textarea")])]
        case "DOM.resolveNode": return ["object": .object(["subtype": .string("node"), "objectId": .string("editor")])]
        case "Runtime.callFunctionOn": return ["result": .object(["type": .string("boolean"), "value": .bool(hit)])]
        case "DOM.getBoxModel":
            operations.append("box")
            let quad = JSONValue.array([0,0,30,0,30,20,0,20].map(JSONValue.int))
            return ["model": .object(["content": quad, "border": quad])]
        case "Page.getLayoutMetrics": return ["cssVisualViewport": .object(["pageX": .int(25), "pageY": .int(40), "clientWidth": .int(1280), "clientHeight": .int(320), "scale": .int(1)])]
        case "DOM.scrollIntoViewIfNeeded", "DOM.focus":
            #expect(params["backendNodeId"] == .int(9)); operations.append(method == "DOM.focus" ? "focus" : "scroll"); return [:]
        case "Input.dispatchMouseEvent":
            #expect(params["x"]?.doubleValue == 15 && params["y"]?.doubleValue == 10)
            operations.append(params["type"]?.stringValue ?? "missing"); return [:]
        case "Input.insertText": operations.append("insert:" + (params["text"]?.stringValue ?? "missing")); return [:]
        case "Input.dispatchKeyEvent":
            #expect(params["windowsVirtualKeyCode"] == .int(13)); operations.append(params["type"]?.stringValue ?? "missing"); return [:]
        case "Page.captureScreenshot": return try capture(params)
        default: throw MCLError(code: .unsupported, message: "Unexpected fixture method: \(method)")
        }
    }
}
