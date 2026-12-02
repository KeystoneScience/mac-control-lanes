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
        let edge = maxEdge ?? (crop == nil ? 640 : 1280)
        guard [bounds.x, bounds.y, bounds.width, bounds.height, requested.x, requested.y, requested.width, requested.height].allSatisfy(\.isFinite),
              bounds.width > 0, bounds.height > 0, requested.x >= 0, requested.y >= 0, requested.width > 0, requested.height > 0,
              requested.x + requested.width <= bounds.width, requested.y + requested.height <= bounds.height,
              edge > 0 else { throw MCLError(code: .invalidRequest, message: "Invalid window-local crop or maximum edge.") }
        return (requested.cgRect, min(edge, 1600))
    }

    func capture(window: WindowDescriptor, crop: RectValue?, maxEdge: Int?, preflight: @Sendable () throws -> Void) async throws -> ImagePayload {
        let (_, edge) = try Self.geometry(bounds: window.bounds, crop: crop, maxEdge: maxEdge)
        guard window.isOnScreen, !window.isMinimized, !window.isShelved else {
            throw MCLError(code: .visibilityUnverified, message: "Window is offstage.")
        }
        func check() throws {
            try preflight()
            guard NativeWindows.startTime(window.process.pid) == window.process.startTimeMicros else {
                throw MCLError(code: .staleRef, message: "Capture process generation changed.")
            }
        }
        try check()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        try check()
        let matches = content.windows.filter { $0.windowID == window.windowID && $0.owningApplication?.processID == window.process.pid }
        guard matches.count == 1, let target = matches.first, target.owningApplication?.bundleIdentifier == window.process.bundleID,
              target.isOnScreen, target.frame == window.bounds.cgRect else { throw MCLError(code: .windowTargetUnverified, message: "Capture window owner or geometry changed.") }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let size = target.frame.size
        guard filter.contentRect.size == size, filter.pointPixelScale.isFinite, filter.pointPixelScale > 0 else {
            throw MCLError(code: .visibilityUnverified, message: "Capture geometry is unverified.")
        }
        let outputScale = crop == nil ? Double(edge) / max(size.width, size.height) : Double(filter.pointPixelScale)
        let scale = min(Double(filter.pointPixelScale), outputScale,
                        8192 / max(size.width, size.height), sqrt(16_777_216 / (size.width * size.height)))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((size.width * scale).rounded()))
        config.height = max(1, Int((size.height * scale).rounded()))
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.captureResolution = .best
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

public enum WindowFrameDelta {
    case unchanged
    case region(logical: RectValue, pixels: CGRect, image: CGImage)
    case full

    public static func compare(from previous: CGImage, to current: CGImage, bounds: RectValue) -> WindowFrameDelta {
        let width = current.width, height = current.height
        guard width == previous.width, height == previous.height, width > 0, height > 0,
              max(width, height) <= 8192, width * height <= 16_777_216,
              (try? WindowCapturer.geometry(bounds: bounds, crop: nil, maxEdge: nil)) != nil,
              current.bitsPerComponent == 8, previous.bitsPerComponent == 8,
              let space = current.colorSpace, space.model == .rgb, let otherSpace = previous.colorSpace,
              CFEqual(space, otherSpace), !current.isMask, !previous.isMask else { return .full }

        func band(_ image: CGImage, top: Int, rows: Int) -> CGContext? {
            let box = CGRect(x: 0, y: top, width: width, height: rows)
            guard let strip = image.cropping(to: box),
                  let bitmap = CGContext(data: nil, width: width, height: rows, bitsPerComponent: 16, bytesPerRow: width * 8,
                                         space: space, bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            bitmap.setBlendMode(.copy)
            bitmap.interpolationQuality = .none
            bitmap.draw(strip, in: CGRect(origin: .zero, size: box.size))
            return bitmap
        }

        let tile = 32
        var left = width, right = -1, top = height, bottom = -1
        for bandTop in stride(from: 0, to: height, by: tile) {
            let rows = min(tile, height - bandTop)
            guard let before = band(previous, top: bandTop, rows: rows), let after = band(current, top: bandTop, rows: rows),
                  let old = before.data, let new = after.data else { return .full }
            let excessive = withExtendedLifetime((before, after)) {
                if memcmp(old, new, rows * width * 8) == 0 { return false }
                for column in stride(from: 0, to: width, by: tile) {
                    let end = min(column + tile, width)
                    for row in 0..<rows {
                        let offset = (width * row + column) * 8
                        if memcmp(old + offset, new + offset, (end - column) * 8) == 0 { continue }
                        for pixel in column..<end {
                            let index = offset + (pixel - column) * 8
                            if memcmp(old + index, new + index, 8) != 0 {
                                left = min(left, pixel); right = max(right, pixel)
                            }
                        }
                        top = min(top, bandTop + row); bottom = max(bottom, bandTop + row)
                        if (right - left + 1) * (bottom - top + 1) * 100 > width * height * 35 { return true }
                    }
                }
                return false
            }
            if excessive { return .full }
        }
        guard right >= left else { return .unchanged }
        let pixels = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        guard let image = current.cropping(to: pixels) else { return .full }
        let xScale = bounds.width / Double(width), yScale = bounds.height / Double(height)
        let logical = RectValue(x: pixels.minX * xScale, y: pixels.minY * yScale,
                                width: pixels.width * xScale, height: pixels.height * yScale)
        return .region(logical: logical, pixels: pixels, image: image)
    }
}
