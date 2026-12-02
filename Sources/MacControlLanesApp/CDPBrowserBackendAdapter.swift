#if MCL_INTEGRATED_TRANSPORTS
import CryptoKit
import Foundation
import MCLBrowserCDP
import MCLBrowserEngine
import MCLContracts

actor CDPBrowserBackendAdapter: BrowserBackendSessionProtocol {
    struct Document: Equatable {
        let frame: String, loader: String, url: String
    }
    let ledger: TabLedger, client: UUID
    let isolatedWorker: Bool
    private let stop: @Sendable () async -> Void
    private var retired = false, released = Set<String>()
    private var revisions: [String: (Document?, UInt64)] = [:]
    private var nextRevision: UInt64 = 0
    static let stale = MCLError(code: .staleRef, message: "The browser document or node is no longer current.")
    static let protected = MCLError(code: .privilegedFrameDenied, message: "A single ordinary frame could not be verified.")

    init(ledger: TabLedger, client: UUID, isolatedWorker: Bool = false, stop: @escaping @Sendable () async -> Void) {
        self.isolatedWorker = isolatedWorker
        self.ledger = ledger; self.client = client; self.stop = stop
    }

    func send(_ method: String, _ id: String, _ fields: CDPFields = [:], loader: String? = nil) async throws -> CDPFields {
        try Task.checkCancellation()
        guard !retired, !released.contains(id) else { throw Self.stale }
        return try await ledger.send(clientID: client, tabHandle: id, method: method, params: fields, expectedLoaderID: loader)
    }

    static func web(_ text: String) -> Bool {
        guard let url = URLComponents(string: text), ["https", "http"].contains(url.scheme?.lowercased()),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return false }
        return true
    }

    private func frame(_ id: String) async throws -> Document {
        let reply = try await send("Page.getFrameTree", id)
        guard let tree = reply["frameTree"], tree["childFrames"].map({ $0 == .array([]) }) ?? true,
              let frame = tree["frame"], frame["parentId"] == nil, let frameID = frame["id"]?.stringValue,
              let loader = frame["loaderId"]?.stringValue, let url = frame["url"]?.stringValue,
              !frameID.isEmpty, !loader.isEmpty, url == "about:blank" || Self.web(url) else { throw Self.protected }
        return Document(frame: frameID, loader: loader, url: url + (frame["urlFragment"]?.stringValue ?? ""))
    }

    private func revision(_ id: String, _ document: Document?) -> UInt64 {
        if let old = revisions[id], old.0 == document { return old.1 }
        nextRevision += 1; revisions[id] = (document, nextRevision); return nextRevision
    }

    func tabs() async throws -> [BrowserBackendTab] {
        guard !retired else { throw Self.stale }
        let summaries = await ledger.tabs(clientID: client).filter { !released.contains($0.handle) }
        let present = Set(summaries.map(\.handle))
        revisions = revisions.filter { present.contains($0.key) }
        var result: [BrowserBackendTab] = []
        for tab in summaries {
            let document = try? await frame(tab.handle)
            try Task.checkCancellation()
            result.append(.init(id: tab.handle, provenance: tab.provenance, url: document?.url ?? tab.url, title: tab.title,
                documentGeneration: revision(tab.handle, document), evaluationAllowed: document.map { Self.web($0.url) } == true && [.created, .createdPopup].contains(tab.provenance)))
        }
        return result
    }

    func current(_ id: String, generation: UInt64) async throws -> Document {
        let value = try await frame(id)
        guard revision(id, value) == generation else { throw Self.stale }
        return value
    }

    func createTab(url: URL?) async throws -> BrowserBackendTab {
        try Task.checkCancellation()
        guard !retired else { throw Self.stale }
        let key = try await ledger.createTab(clientID: client, url: url?.absoluteString ?? "about:blank")
        guard let tab = try await tabs().first(where: { $0.id == key.tabHandle }) else { throw Self.stale }
        return tab
    }

    func closeCreatedTab(id: String) async throws {
        try Task.checkCancellation()
        guard !retired, !released.contains(id) else { throw Self.stale }
        try await ledger.closeTab(clientID: client, tabHandle: id)
        revisions[id] = nil
    }
    func releaseTab(id: String) async throws { released.insert(id); revisions[id] = nil }
    func detachSession() async throws {
        guard !retired else { return }; retired = true
        let report = await ledger.detachSession(clientID: client)
        await stop()
        guard report.detachErrors == 0, report.failed == 0, report.unknown == 0 else {
            throw MCLError(code: .outcomeUnknown, message: "Incomplete browser session teardown.")
        }
    }

    func navigate(tab: BrowserBackendTab, to navigation: BrowserNavigation) async throws -> BrowserNavigationOutcome {
        let before = try await current(tab.id, generation: tab.documentGeneration)
        var destination: String?, committedLoader: String?
        switch navigation {
        case .url(let url):
            destination = url.absoluteString
            let reply = try await send("Page.navigate", tab.id, ["url": .string(url.absoluteString)], loader: before.loader)
            guard reply["errorText"] == nil, reply["isDownload"] != .bool(true), reply["frameId"] == .string(before.frame) else { return .failed }
            committedLoader = reply["loaderId"]?.stringValue
        case .reload: _ = try await send("Page.reload", tab.id, ["loaderId": .string(before.loader)], loader: before.loader)
        case .back, .forward:
            let history = try await send("Page.getNavigationHistory", tab.id, loader: before.loader)
            guard case let .int(offset) = history["currentIndex"], let rows = history["entries"]?.arrayValue,
                  offset >= 0, offset < rows.count else { return .failed }
            let index = Int(offset) + (navigation == .back ? -1 : 1)
            guard rows.indices.contains(index), let entry = rows[index]["id"], let url = rows[index]["url"]?.stringValue, Self.web(url) else { return .failed }
            destination = url
            _ = try await send("Page.navigateToHistoryEntry", tab.id, ["entryId": entry], loader: before.loader)
        }
        let timeout = ContinuousClock.now + .seconds(4)
        repeat {
            let after: Document
            do { after = try await frame(tab.id) }
            catch let error as MCLError where error.code == .staleRef {
                try await Task.sleep(for: .milliseconds(50)); continue
            }
            guard after.frame == before.frame else { throw Self.stale }
            if Self.web(after.url), after.loader != before.loader, committedLoader.map({ $0 == after.loader }) ?? true { return .committed }
            if after.loader == before.loader, after.url != before.url, after.url == destination { return .sameDocument }
            if case .url = navigation, committedLoader == nil, after.url == destination, after.loader == before.loader { return .sameDocument }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < timeout
        return .timedOut
    }

    func accessibilityTree(tab: BrowserBackendTab) async throws -> BrowserAXTree {
        let doc = try await current(tab.id, generation: tab.documentGeneration)
        let nodes = try await safeNodes(id: tab.id, doc: doc)
        return BrowserAXTree(documentGeneration: tab.documentGeneration, frames: [.init(id: doc.frame,
            documentGeneration: tab.documentGeneration, url: doc.url, nodes: nodes)])
    }

    func safeNodes(id: String, doc: Document) async throws -> [CDPFields] {
        let reply = try await send("Accessibility.getFullAXTree", id, ["frameId": .string(doc.frame)], loader: doc.loader)
        guard let nodes = reply["nodes"]?.arrayValue else { throw Self.protected }
        return try nodes.map { raw in
            guard var row = raw.objectValue, row["frameId"].map({ $0 == .string(doc.frame) }) ?? true else { throw Self.protected }
            if row["role"]?["value"]?.stringValue?.lowercased().contains("password") == true || row["secure"] == .bool(true) ||
                row["properties"]?.arrayValue?.contains(where: { $0["name"] == .string("protected") && $0["value"]?["value"] == .bool(true) }) == true {
                row["secure"] = .bool(true); row.removeValue(forKey: "value")
            }
            return row
        }
    }

    func evaluateValue(tab: BrowserBackendTab, expression: String, timeoutMS: Int, maxBytes: Int) async throws -> JSONValue {
        guard tab.evaluationAllowed else { throw Self.protected }
        let doc = try await current(tab.id, generation: tab.documentGeneration)
        _ = try await send("Runtime.enable", tab.id)
        let reply = try await send("Runtime.evaluate", tab.id, ["expression": .string(expression), "awaitPromise": .bool(true),
            "timeout": .int(Int64(timeoutMS)), "returnByValue": .bool(true), "userGesture": .bool(false)], loader: doc.loader)
        guard reply["exceptionDetails"] == nil, let result = reply["result"], result["objectId"] == nil else { throw Self.stale }
        let value = result["value"] ?? .null
        guard try JSONEncoder().encode(value).count <= maxBytes else { throw MCLError(code: .unsupported, message: "Browser result exceeds byte budget.") }
        return value
    }
}
#endif
