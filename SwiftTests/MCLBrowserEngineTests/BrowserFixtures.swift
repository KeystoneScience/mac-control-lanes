import CryptoKit
import Foundation
import MCLContracts
@testable import MCLBrowserEngine

typealias Fields = [String: JSONValue]

actor FixtureBackend: BrowserBackendSessionProtocol {
    var pages: [BrowserBackendTab] = [
        .init(id: "private-created", provenance: .created, url: "https://example.test/form", documentGeneration: 1, evaluationAllowed: true),
        .init(id: "private-borrowed", provenance: .borrowed, url: "https://share.test/", documentGeneration: 1, evaluationAllowed: true),
        .init(id: "forbidden", provenance: .unowned, url: "chrome://settings", documentGeneration: 1)
    ]
    var nav = BrowserNavigationOutcome.committed
    var writes: [BrowserNodeAction] = [], validated: [Int] = [], closed: [String] = [], released: [String] = []
    var failAt: Int?, unknownAt: Int?, navigateAt: Int?, staleNode: Int?, captures: [BrowserNodeBinding?] = []
    var evalCount = 0, detached = false, frameGeneration: UInt64 = 1
    var rasterOverride: BrowserRaster?, teardownErrors = Set<String>()
    func setRaster(_ raster: BrowserRaster?) { rasterOverride = raster }
    func setTeardownErrors(_ errors: Set<String>) { teardownErrors = errors }
    func simulate(fail: Int? = nil, unknown: Int? = nil, navigate: Int? = nil, stale: Int? = nil) { failAt = fail; unknownAt = unknown; navigateAt = navigate; staleNode = stale }
    func changeFrame() { frameGeneration += 1 }
    func navigation(_ outcome: BrowserNavigationOutcome) { nav = outcome }
    func tabs() throws -> [BrowserBackendTab] { if teardownErrors.contains("list") { throw failure(.busy) }; return pages }
    func createTab(url: URL?) -> BrowserBackendTab {
        let tab = BrowserBackendTab(id: UUID().uuidString, provenance: .created, url: url?.absoluteString ?? "about:blank", documentGeneration: 1, evaluationAllowed: true)
        pages.append(tab); return tab
    }
    func closeCreatedTab(id: String) throws { closed.append(id); if teardownErrors.contains(id) { throw failure(.outcomeUnknown) }; pages.removeAll { $0.id == id } }
    func releaseTab(id: String) throws { released.append(id); if teardownErrors.contains(id) { throw failure(.outcomeUnknown) }; pages.removeAll { $0.id == id } }
    func detachSession() throws { detached = true; if teardownErrors.contains("detach") { throw failure(.outcomeUnknown) } }
    func navigate(tab: BrowserBackendTab, to: BrowserNavigation) -> BrowserNavigationOutcome {
        if nav == .committed, let index = pages.firstIndex(where: { $0.id == tab.id }) {
            let url: String
            if case .url(let target) = to { url = target.absoluteString } else { url = tab.url }
            pages[index] = .init(id: tab.id, provenance: tab.provenance, url: url, documentGeneration: tab.documentGeneration + 1, evaluationAllowed: tab.evaluationAllowed)
        }
        return nav
    }
    func accessibilityTree(tab: BrowserBackendTab) -> BrowserAXTree {
        func row(_ id: Int, _ role: String, _ name: String) -> Fields {
            ["nodeId": .string("ax\(id)"), "backendDOMNodeId": .int(Int64(id)), "role": .object(["value": .string(role)]), "name": .object(["value": .string(name)])]
        }
        var nodes = [row(1, "form", "Billing")]
        for id in 2...71 {
            var child = row(id, id <= 11 ? "textbox" : "checkbox", "Field \(id)")
            child["parentId"] = .string("ax1")
            if id == 2 { child["secure"] = .bool(true); child["value"] = .object(["value": .string("hidden-password")]) }
            nodes.append(child)
        }
        return .init(documentGeneration: tab.documentGeneration, frames: [.init(id: "main", documentGeneration: frameGeneration, url: tab.url, nodes: nodes),
            .init(id: "excluded", documentGeneration: 1, url: "chrome-extension://example/", nodes: [row(42, "heading", "private-extension")])])
    }
    func validate(binding: BrowserNodeBinding, action: BrowserNodeAction?) throws {
        validated.append(binding.backendDOMNodeID)
        guard binding.frameID == "main", binding.frameGeneration == frameGeneration, binding.backendDOMNodeID != staleNode,
              pages.first(where: { $0.id == binding.tabID })?.documentGeneration == binding.documentGeneration else { throw MCLError(code: .staleRef, message: "private-backend-detail") }
    }
    func perform(binding: BrowserNodeBinding, action: BrowserNodeAction) throws -> BrowserWriteOutcome {
        try validate(binding: binding, action: action)
        writes.append(action)
        if writes.count == navigateAt, let tab = pages.first(where: { $0.id == binding.tabID }) { _ = navigate(tab: tab, to: .reload) }
        if writes.count == unknownAt { throw MCLError(code: .timeout, message: "secret: test") }
        return writes.count == failAt ? .failed : .ok
    }
    func evaluateValue(tab: BrowserBackendTab, expression: String, timeoutMS: Int, maxBytes: Int) async throws -> JSONValue {
        evalCount += 1
        if expression == "slow" { try await Task.sleep(for: .seconds(30)) }
        return expression == "huge" ? .string(String(repeating: "x", count: maxBytes + 1)) : .int(42)
    }
    func captureViewport(tab: BrowserBackendTab, clip: BrowserNodeBinding?) -> BrowserRaster {
        captures.append(clip)
        if let rasterOverride { return rasterOverride }
        let sample = Data([0x89, 0x50, 0x4e, 0x47, UInt8(truncatingIfNeeded: captures.count)])
        return .init(png: sample, width: 20, height: 15, pixelSHA256: SHA256.hash(data: Data(repeating: 0, count: 20 * 15 * 4)))
    }
}

actor FixtureProjector: SemanticProjectorProtocol {
    let snapshotText: String?
    init(snapshotText: String? = nil) { self.snapshotText = snapshotText }
    var latest: [SemanticNode] = [], lastLimit = 0, previous: [String: String] = [:], images: [String: String] = [:]
    func project(snapshot: SemanticSnapshot, clientID: String, sinceReceipt: String?, budget: ProjectionBudget) -> ProjectedView {
        latest = snapshot.nodes
        let same = previous[clientID] == sinceReceipt && sinceReceipt == snapshot.revision
        let boxes = snapshot.nodes.filter { $0.role == "checkbox" }.count
        let count = boxes >= budget.listCollapseThreshold ? boxes - 1 : 0
        previous[clientID] = snapshot.revision
        return .init(receipt: snapshot.revision, mode: same ? "same" : "full", compactText: snapshotText ?? (count > 0 ? "\(boxes) checkboxes" : "\(latest.count) nodes"), complete: count == 0, omittedCount: count, nodes: latest)
    }
    func find(snapshot: SemanticSnapshot, query: FindQuery) -> FindResult {
        lastLimit = query.limit
        let nodes = snapshot.nodes.filter { (query.role == nil || $0.role == query.role) && (query.text == nil || $0.label?.contains(query.text!) == true) }
        let start = Int(query.cursor ?? "0")!, page = nodes.dropFirst(start).prefix(query.limit)
        let labels = Dictionary(uniqueKeysWithValues: snapshot.nodes.compactMap { node in node.label.map { (node.ref, $0) } })
        return .init(receipt: snapshot.revision, matches: page.map { .init(node: $0, ancestorContext: $0.parentRef.flatMap { labels[$0] }, score: 1) }, coverage: "loaded", cursor: start + page.count < nodes.count ? String(start + page.count) : nil, compactText: "matches")
    }
    func deduplicateImage(clientID: String, targetHandle: String, payload: ImagePayload, force: Bool) -> ImagePayload {
        let key = clientID + targetHandle
        defer { images[key] = payload.dataBase64 }
        return images[key] == payload.dataBase64 && !force ? .init(imageID: payload.imageID, sha256: payload.sha256, mimeType: payload.mimeType, width: payload.width, height: payload.height, sameImage: true) : payload
    }
}

struct BrowserFixture {
    let backend: FixtureBackend, projector: FixtureProjector, engine: CompactBrowserEngine
    let context = SessionContext(clientID: "test", laneID: "chrome-test", laneKind: .chrome)
    init(snapshotText: String? = nil, reader: ChromeProfileAuthReader = .init(profiles: [])) {
        let backend = FixtureBackend(), projector = FixtureProjector(snapshotText: snapshotText)
        self.backend = backend; self.projector = projector
        engine = CompactBrowserEngine(projector: projector, authReader: reader, openSession: { _ in backend })
    }
    func call(_ name: String, _ args: Fields = [:]) async -> MCPCallResult { await engine.handleBrowserTool(name: name, arguments: args, context: context) }
    func fields() async -> [JSONValue] {
        let result = await call("browser_find", ["role": .string("textbox"), "limit": .int(10)])
        return (result.structuredContent?["matches"]?.arrayValue ?? []).compactMap { $0["ref"] }
    }
}
