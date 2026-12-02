import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import MCLContracts
import ScreenCaptureKit
import UniformTypeIdentifiers

struct WindowCapturer {
    static func geometry(bounds: RectValue, crop: RectValue?, maxEdge: Int?) throws -> (roi: CGRect, edge: Int) {
        let extent = CGRect(origin: .zero, size: CGSize(width: bounds.width, height: bounds.height))
        let requested = crop ?? RectValue(extent)
        guard [bounds.width, bounds.height, requested.x, requested.y, requested.width, requested.height].allSatisfy(\.isFinite),
              bounds.width > 0, bounds.height > 0, requested.x >= 0, requested.y >= 0, requested.width > 0, requested.height > 0,
              requested.x + requested.width <= bounds.width, requested.y + requested.height <= bounds.height,
              (maxEdge ?? 768) > 0 else { throw MCLError(code: .invalidRequest, message: "Invalid window-local crop or maximum edge.") }
        return (requested.cgRect, min(maxEdge ?? 768, 1600))
    }

    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload {
        let (roi, edge) = try Self.geometry(bounds: window.bounds, crop: crop, maxEdge: maxEdge)
        func check() throws {
            try preflight()
            guard NativeWindows.startTime(window.process.pid) == window.process.startTimeMicros else {
                throw MCLError(code: .staleRef, message: "Capture process generation changed.")
            }
        }
        try check()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        try check()
        let matches = content.windows.filter { $0.windowID == window.windowID && $0.owningApplication?.processID == window.process.pid }
        guard matches.count == 1, let target = matches.first, target.owningApplication?.bundleIdentifier == window.process.bundleID,
              target.frame == window.bounds.cgRect else { throw MCLError(code: .windowTargetUnverified, message: "Capture window owner or geometry changed.") }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let size = target.frame.size
        guard filter.contentRect.size == size, filter.pointPixelScale.isFinite, filter.pointPixelScale > 0 else {
            throw MCLError(code: .visibilityUnverified, message: "Capture geometry is unverified.")
        }
        let scale = min(Double(filter.pointPixelScale), Double(edge) / max(roi.width, roi.height),
                        8192 / max(size.width, size.height), sqrt(16_777_216 / (size.width * size.height)))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((size.width * scale).rounded()))
        config.height = max(1, Int((size.height * scale).rounded()))
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.showsCursor = false
        config.showMouseClicks = false
        config.capturesAudio = false
        config.includeChildWindows = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        try check()
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try check()
        guard image.width == config.width, image.height == config.height else {
            throw MCLError(code: .visibilityUnverified, message: "Capture returned unexpected pixel dimensions.")
        }
        return try encode(image, bounds: window.bounds, crop: crop, maxEdge: edge)
    }

    func encode(_ frame: CGImage, bounds: RectValue, crop: RectValue?, maxEdge: Int?) throws -> ImagePayload {
        let (roi, edge) = try Self.geometry(bounds: bounds, crop: crop, maxEdge: maxEdge)
        let horizontal = Double(frame.width) / bounds.width
        let vertical = Double(frame.height) / bounds.height
        let box = CGRect(x: ceil(roi.minX * horizontal), y: ceil(roi.minY * vertical),
                         width: floor(roi.maxX * horizontal) - ceil(roi.minX * horizontal),
                         height: floor(roi.maxY * vertical) - ceil(roi.minY * vertical))
        guard box.size.width >= 1, box.size.height >= 1, let source = (crop == nil ? frame : frame.cropping(to: box)) else {
            throw MCLError(code: .invalidRequest, message: "Crop contains no complete pixels.")
        }
        let logical = crop == nil ? CGRect(origin: .zero, size: bounds.cgRect.size) :
            CGRect(x: box.minX / horizontal, y: box.minY / vertical, width: box.width / horizontal, height: box.height / vertical)
        var longest = min(edge, max(source.width, source.height))
        while longest >= 1 {
            let ratio = Double(longest) / Double(max(source.width, source.height))
            let width = max(1, Int((Double(source.width) * ratio).rounded()))
            let height = max(1, Int((Double(source.height) * ratio).rounded()))
            let scaled: CGImage
            if width == source.width && height == source.height { scaled = source }
            else {
                guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { break }
                bitmap.interpolationQuality = .high
                bitmap.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
                guard let drawn = bitmap.makeImage() else { break }
                scaled = drawn
            }
            for type in [UTType.png, .jpeg] {
                let data = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { continue }
                let options: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.65] : [:]
                CGImageDestinationAddImage(destination, scaled, options as CFDictionary)
                guard CGImageDestinationFinalize(destination), data.length <= MCLConstants.maxInlineImageBytes else { continue }
                let bytes = data as Data
                let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                return ImagePayload(imageID: "img_" + sha, sha256: sha, mimeType: type == .png ? "image/png" : "image/jpeg",
                                    width: width, height: height, scale: Double(width) / logical.width,
                                    cropOrigin: crop == nil ? nil : RectValue(logical), dataBase64: bytes.base64EncodedString())
            }
            longest = longest * 2 / 3
        }
        throw MCLError(code: .unsupported, message: "Cannot encode a bounded window image.")
    }
}
