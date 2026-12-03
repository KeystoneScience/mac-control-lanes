import CoreGraphics
import Foundation
import MCLContracts
import Synchronization
import Testing
@testable import MCLDesktopObserve

let fixtureContext = SessionContext(clientID: "owner", laneID: "mac", laneKind: .desktop)
let activeEvidence = SessionEvidence(onConsole: true, loginDone: true)
let fixtureGrants = PermissionSnapshot(accessibility: .granted, screenRecording: .granted, eventSynthesis: .denied)

func fixtureWindow(title: String = "Old title", document: String? = "note:42", start: UInt64 = 9_007_199_254_740_992,
                   generation: UInt64 = 1) -> WindowDescriptor {
    WindowDescriptor(handle: "", windowID: 81, process: ProcessIdentity(pid: 17, startTimeMicros: start, bundleID: "com.apple.Notes"),
                     title: title, bounds: RectValue(x: -300, y: 70, width: 120, height: 60), documentID: document, generation: generation)
}

struct TreeRow {
    var role = "AXGroup"
    var subrole: String?
    var title: String?
    var value: String?
    var children: [Int] = []
}

final class FixtureTree: AXTreeReader, Sendable {
    let rows: [Int: TreeRow]
    let detailReads = Mutex([Int]())
    let pages = Mutex([Int]())
    let focus: Int?
    let parentHints: [Int: Int]
    init(_ rows: [Int: TreeRow], focus: Int? = nil, parentHints: [Int: Int] = [:]) {
        self.rows = rows; self.focus = focus; self.parentHints = parentHints
    }
    func kind(_ id: Int) throws -> AXKind {
        guard let row = rows[id] else { throw AXReadFailure.unavailable }
        return AXKind(role: row.role, subrole: row.subrole)
    }
    func panelTitle(_ id: Int) -> String? { rows[id]?.title }
    func details(_ id: Int, kind: AXKind) -> AXDetails {
        detailReads.withLock { $0.append(id) }
        return AXDetails(label: rows[id]?.title, value: rows[id]?.value, focused: id == focus)
    }
    func count(_ id: Int) -> Int { rows[id]?.children.count ?? 0 }
    func parent(_ element: Int) -> Int? { parentHints[element] ?? rows.first { $0.value.children.contains(element) }?.key }
    func children(_ id: Int, offset: Int, limit: Int) -> [Int] {
        pages.withLock { $0.append(limit) }
        return Array((rows[id]?.children ?? []).dropFirst(offset).prefix(limit))
    }
    func scan(_ scanner: AXScanner = AXScanner(), window: WindowDescriptor = fixtureWindow(), expired: () -> Bool = { false }) -> SemanticSnapshot {
        scanner.scan(self, root: 0, window: window, lane: "mac", expired: expired, focus: { self.focus }, reference: { "r\($0)" })
    }
}

func makeFrame(width: Int, height: Int, noise: Bool = false, changedPixels: [CGPoint] = []) throws -> CGImage {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    var seed: UInt32 = 23
    for index in stride(from: 0, to: bytes.count, by: 4) {
        if noise {
            seed = 1_664_525 &* seed &+ 1_013_904_223
            bytes[index] = UInt8(truncatingIfNeeded: seed >> 24)
            bytes[index + 1] = UInt8(truncatingIfNeeded: seed >> 16)
            bytes[index + 2] = UInt8(truncatingIfNeeded: seed >> 8)
        } else {
            bytes[index] = index / (width * 4) < height / 2 ? 255 : 0
            bytes[index + 1] = 0
            bytes[index + 2] = 255 - bytes[index]
        }
    }
    for point in changedPixels { bytes[(width * Int(point.y) + Int(point.x)) * 4 + 1] ^= 1 }
    let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
    return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4 * width,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
}

final class FixtureBackend: DesktopObservationBackend, Sendable {
    struct State: Sendable {
        var evidence: SessionEvidence? = activeEvidence
        var grants = fixtureGrants
        var rows = [fixtureWindow()]
        var inventoryCalls = 0
        var surfaces: [DesktopSurface] = []
        var captureCalls = 0
        var mapped = true
        var lockDuringCapture = false
        var replaceDocumentDuringCapture = false
        var secureAfterCapture = false
    }
    let state = Mutex(State())
    let tree: FixtureTree
    init(_ tree: FixtureTree = FixtureTree([0: TreeRow(role: "AXWindow", children: [1]), 1: TreeRow(role: "AXButton", title: "Save")])) { self.tree = tree }

    func inventory(bundleID: String?, windowID: UInt32?, accessibility: Bool) -> [WindowDescriptor] {
        state.withLock { state in
            state.inventoryCalls += 1
            return state.rows.filter { (bundleID == nil || $0.process.bundleID == bundleID) && (windowID == nil || $0.windowID == windowID) }
        }
    }
    func scan(window: WindowDescriptor, surface: DesktopSurface, lane: String) -> SemanticSnapshot? {
        let (mapped, secure) = state.withLock { $0.surfaces.append(surface); return ($0.mapped, $0.secureAfterCapture && $0.captureCalls > 0) }
        if secure { return FixtureTree([0: TreeRow(role: "AXSecureTextField")]).scan(window: window) }
        return mapped ? tree.scan(window: window) : nil
    }
    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload {
        try preflight()
        state.withLock {
            $0.captureCalls += 1
            if $0.lockDuringCapture { $0.evidence = SessionEvidence(locked: true, onConsole: true, loginDone: true) }
            if $0.replaceDocumentDuringCapture { $0.rows = [fixtureWindow(document: "different")] }
        }
        return try WindowCapturer().encode(makeFrame(width: 240, height: 120), bounds: window.bounds, crop: crop, maxEdge: maxEdge)
    }
    func service(context: SessionContext = fixtureContext, projector: FixtureProjector = FixtureProjector()) -> DesktopObserverService {
        DesktopObserverService(context: context, projector: projector,
                               oracle: SessionOracle { self.state.withLock { $0.evidence } },
                               permissions: PermissionProbe { self.state.withLock { $0.grants } }, backend: self)
    }
}

actor FixtureProjector: SemanticProjectorProtocol {
    var previousImage: String?
    var calls = 0
    func project(snapshot: SemanticSnapshot, clientID: String, sinceReceipt: String?, budget: ProjectionBudget) -> ProjectedView {
        calls += 1
        return ProjectedView(receipt: "receipt", mode: sinceReceipt == "receipt" ? "same" : "full",
                             compactText: snapshot.nodes.compactMap(\.label).joined(separator: " "), complete: snapshot.complete, nodes: snapshot.nodes)
    }
    func find(snapshot: SemanticSnapshot, query: FindQuery) -> FindResult {
        FindResult(receipt: "found", matches: [], coverage: "complete", compactText: query.text ?? "")
    }
    func deduplicateImage(clientID: String, targetHandle: String, payload: ImagePayload, force: Bool) -> ImagePayload {
        defer { previousImage = payload.imageID }
        guard previousImage == payload.imageID else { return payload }
        return ImagePayload(imageID: payload.imageID, sha256: payload.sha256, mimeType: payload.mimeType, width: payload.width,
                            height: payload.height, scale: payload.scale, cropOrigin: payload.cropOrigin, sameImage: true)
    }
}

func expectCode(_ code: MCLErrorCode, _ operation: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async {
    do { try await operation(); Issue.record("Expected \(code.rawValue)", sourceLocation: sourceLocation) }
    catch let error as MCLError { #expect(error.code == code, sourceLocation: sourceLocation) }
    catch { Issue.record("Unexpected error: \(error)", sourceLocation: sourceLocation) }
}
