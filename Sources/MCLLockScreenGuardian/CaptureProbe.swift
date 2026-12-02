import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Outcome of capturing one real, non-guardian window while the opaque curtain covers every display.
struct CaptureProbeResult: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable {
        case captured
        case permissionDenied = "permission_denied"
        case noTarget = "no_target"
        case failed
    }

    var status: Status
    var windowID: UInt32?
    var ownerName: String?
    var windowWidth: Int?
    var windowHeight: Int?
    var pixelWidth: Int?
    var pixelHeight: Int?
    /// `true` when the captured frame is essentially the curtain colour — i.e. the probe saw the curtain.
    var looksLikeCurtain: Bool?
    /// Set by the caller: the curtain was raised and verified for the whole capture.
    var curtainRaisedDuringCapture: Bool?
    var durationMs: Int
    var error: String?
}

/// Single-window ScreenCaptureKit probe for `--test-curtain --capture-probe`.
///
/// Uses `SCContentFilter(desktopIndependentWindow:)`, which renders the selected window itself rather than a
/// crop of the composited display, so an ordinary covering window (the curtain) must not appear in the frame.
/// Never prompts: without an existing Screen Recording grant it reports `permission_denied`.
enum CaptureProbe {
    static let minimumEdge: CGFloat = 100
    private static let maximumEdgePixels: CGFloat = 1600

    static func run(excludingPID ownPID: pid_t) async -> CaptureProbeResult {
        let started = ContinuousClock.now
        func elapsed() -> Int {
            let duration = ContinuousClock.now - started
            return Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
        }
        guard CGPreflightScreenCaptureAccess() else {
            return CaptureProbeResult(status: .permissionDenied, durationMs: elapsed(),
                                      error: "Screen Recording is not granted; the probe never prompts.")
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let candidates = content.windows.filter { window in
                guard let owner = window.owningApplication, owner.processID != ownPID, window.isOnScreen,
                    window.windowLayer == 0
                else { return false }
                return window.frame.width >= minimumEdge && window.frame.height >= minimumEdge
            }
            guard let target = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
            else {
                return CaptureProbeResult(status: .noTarget, durationMs: elapsed(),
                                          error: "No on-screen non-guardian window of at least 100×100 points.")
            }

            let filter = SCContentFilter(desktopIndependentWindow: target)
            let size = target.frame.size
            let pointScale = CGFloat(filter.pointPixelScale.isFinite && filter.pointPixelScale > 0 ? filter.pointPixelScale : 1)
            let scale = min(pointScale, maximumEdgePixels / max(size.width, size.height))
            let configuration = SCStreamConfiguration()
            configuration.width = max(1, Int((size.width * scale).rounded()))
            configuration.height = max(1, Int((size.height * scale).rounded()))
            configuration.scalesToFit = true
            configuration.preservesAspectRatio = true
            configuration.showsCursor = false
            configuration.capturesAudio = false
            configuration.ignoreShadowsSingleWindow = true

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            var result = CaptureProbeResult(
                status: .captured, windowID: target.windowID, ownerName: target.owningApplication?.applicationName,
                windowWidth: Int(size.width.rounded()), windowHeight: Int(size.height.rounded()),
                pixelWidth: image.width, pixelHeight: image.height, looksLikeCurtain: looksLikeCurtain(image),
                durationMs: elapsed())
            if image.width <= 0 || image.height <= 0 {
                result.status = .failed
                result.error = "Capture returned an empty image."
            }
            return result
        } catch {
            return CaptureProbeResult(status: .failed, durationMs: elapsed(), error: String(describing: error))
        }
    }

    /// Downsamples to 24×24 and reports whether ≥98 % of the pixels match the curtain fill (≈15/255 grey).
    static func looksLikeCurtain(_ image: CGImage) -> Bool? {
        let edge = 24
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(data: nil, width: edge, height: edge, bitsPerComponent: 8, bytesPerRow: edge * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: edge, height: edge))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: edge * edge * 4)
        let target = 15
        var matches = 0
        for index in 0..<(edge * edge) {
            let base = index * 4
            let close = (0..<3).allSatisfy { abs(Int(pixels[base + $0]) - target) <= 6 }
            if close { matches += 1 }
        }
        return Double(matches) / Double(edge * edge) >= 0.98
    }
}
