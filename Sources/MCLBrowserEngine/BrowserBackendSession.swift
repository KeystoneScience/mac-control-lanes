import CryptoKit
import Foundation
import MCLContracts

public struct BrowserBackendTab: Sendable, Equatable {
    public let id: String
    public let provenance: TabProvenance
    public let url: String
    public let title: String
    public let documentGeneration: UInt64
    public let evaluationAllowed: Bool

    public init(id: String, provenance: TabProvenance, url: String, title: String = "", documentGeneration: UInt64, evaluationAllowed: Bool = false) {
        self.id = id
        self.provenance = provenance
        self.url = url
        self.title = title
        self.documentGeneration = documentGeneration
        self.evaluationAllowed = evaluationAllowed
    }
}

public struct BrowserNodeBinding: Hashable, Sendable {
    public let tabID: String
    public let documentGeneration: UInt64
    public let frameID: String
    public let frameGeneration: UInt64
    public let backendDOMNodeID: Int
}

public struct BrowserAXFrame: Sendable {
    public let id: String
    public let documentGeneration: UInt64
    public let url: String
    public let nodes: [[String: JSONValue]]

    public init(id: String, documentGeneration: UInt64, url: String, nodes: [[String: JSONValue]]) {
        self.id = id
        self.documentGeneration = documentGeneration
        self.url = url
        self.nodes = nodes
    }
}

public struct BrowserAXTree: Sendable {
    public let documentGeneration: UInt64
    public let frames: [BrowserAXFrame]
    public let complete: Bool

    public init(documentGeneration: UInt64, frames: [BrowserAXFrame], complete: Bool = true) {
        self.documentGeneration = documentGeneration
        self.frames = frames
        self.complete = complete
    }
}

public enum BrowserNavigation: Sendable, Equatable {
    case url(URL), back, forward, reload
}

public enum BrowserNavigationOutcome: String, Sendable {
    case committed, sameDocument = "same_document", failed, timedOut = "timed_out"
}

public enum BrowserNodeAction: Sendable, Equatable {
    case click, hover, type(String), press(String), select([String]), check(Bool)
}

public enum BrowserWriteOutcome: String, Sendable {
    case ok, failed, unknown
}

public struct BrowserRaster: Sendable {
    public let data: Data
    public let mimeType: String
    public var png: Data { data }
    public let width: Int
    public let height: Int
    public let pixelSHA256: SHA256.Digest
    public let cropOrigin: RectValue?
    public init(png: Data, width: Int, height: Int, pixelSHA256: SHA256.Digest, cropOrigin: RectValue? = nil) {
        self.init(data: png, mimeType: "image/png", width: width, height: height, pixelSHA256: pixelSHA256, cropOrigin: cropOrigin)
    }
    public init(data: Data, mimeType: String, width: Int, height: Int, pixelSHA256: SHA256.Digest, cropOrigin: RectValue? = nil) {
        self.data = data
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.pixelSHA256 = pixelSHA256
        self.cropOrigin = cropOrigin
    }
}

/// One authorized client/lane generation. The adapter is the final authority at dispatch:
/// it must reject revoked tabs, stale documents/frames, and excluded child realms even mid-call.
/// IDs are non-reusable within a session (including re-grants). No browser-wide listing or close.
public protocol BrowserBackendSessionProtocol: Sendable {
    func tabs() async throws -> [BrowserBackendTab]
    func createTab(url: URL?) async throws -> BrowserBackendTab
    func closeCreatedTab(id: String) async throws
    func releaseTab(id: String) async throws
    /// Retire the scoped attachment and any initial bootstrap lease; never close the user's browser.
    func detachSession() async throws
    /// Confirm the destination of history operations and the final committed document are
    /// permitted web content. A command ACK alone is not a committed navigation.
    func navigate(tab: BrowserBackendTab, to: BrowserNavigation) async throws -> BrowserNavigationOutcome
    /// Accessibility.getFullAXTree per permitted frame; identify secure values before they reach the engine.
    func accessibilityTree(tab: BrowserBackendTab) async throws -> BrowserAXTree
    func validate(binding: BrowserNodeBinding, action: BrowserNodeAction?) async throws
    /// Revalidate the binding at actual input dispatch. Stale/policy errors signify no dispatch;
    /// any ambiguous effect must return `.unknown`. Never submit as a side effect of filling.
    func perform(binding: BrowserNodeBinding, action: BrowserNodeAction) async throws -> BrowserWriteOutcome
    /// Validated ordinary main-page context, returnByValue, no user gesture; enforce the provided
    /// deadline (including unresolved promises) and byte budget before returning a value.
    func evaluateValue(tab: BrowserBackendTab, expression: String, timeoutMS: Int, maxBytes: Int) async throws -> JSONValue
    /// Page.captureScreenshot on the authorized document, clipping to the verified live node if present.
    /// Refuse if protected/unknown frame pixels cannot be excluded. Hash tightly packed sRGB
    /// RGBA8 pixels in row order, not PNG bytes (metadata and compression can differ).
    func captureViewport(tab: BrowserBackendTab, clip: BrowserNodeBinding?) async throws -> BrowserRaster
    func captureViewport(tab: BrowserBackendTab, clip: BrowserNodeBinding?, intent: BrowserCaptureIntent) async throws -> BrowserRaster
}

typealias Arguments = [String: JSONValue]

func failure(_ code: MCLErrorCode) -> MCLError {
    MCLError(code: code, message: code == .staleRef ? "Reference expired or belongs to another tab." : code.rawValue,
             nextHint: code == .staleRef ? "Take a scoped snapshot." : nil)
}

func ordinaryURL(_ raw: String) -> URL? {
    guard raw.utf8.count <= 8192, !raw.contains("\\"), !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
          let url = URL(string: raw, encodingInvalidCharacters: false), ["http", "https"].contains(url.scheme?.lowercased()),
          let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
    return url
}

func integer(_ value: JSONValue?) -> Int? {
    guard case let .int(number) = value else { return nil }
    return Int(exactly: number)
}

func webOwned(_ provenance: TabProvenance) -> Bool { provenance == .created || provenance == .createdPopup }

func originOnly(_ raw: String) -> String {
    guard let url = ordinaryURL(raw), var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
    parts.path = ""; parts.query = nil; parts.fragment = nil
    return parts.string ?? ""
}

func wire(_ summary: String, _ fields: Arguments, error: Bool = false) -> MCPCallResult {
    .text(summary, isError: error, structured: .object(fields))
}
