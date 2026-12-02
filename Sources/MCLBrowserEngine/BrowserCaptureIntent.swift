import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import MCLContracts

public enum BrowserCaptureIntent: Sendable, Equatable {
    case overview, detail, nativeViewport

    public var format: String { self == .overview ? "jpeg" : "png" }
    public var quality: Int? { self == .overview ? 72 : nil }

    public func scale(forLongEdge edge: Double) -> Double {
        self == .overview && edge.isFinite && edge > 640 ? 640 / edge : 1
    }

    public func clip(element: RectValue, viewport: RectValue) -> RectValue? {
        guard self == .detail else { return nil }
        func rect(_ value: RectValue) -> CGRect? {
            guard [value.x, value.y, value.width, value.height, value.x + value.width, value.y + value.height].allSatisfy(\.isFinite),
                  value.width > 0, value.height > 0 else { return nil }
            return CGRect(x: value.x, y: value.y, width: value.width, height: value.height)
        }
        guard let bounds = rect(element), let view = rect(viewport) else { return nil }
        let visible = bounds.intersection(view)
        guard !visible.isEmpty else { return nil }
        let padded = visible.insetBy(dx: -8, dy: -8).intersection(view)
        return RectValue(x: padded.minX, y: padded.minY, width: padded.width, height: padded.height)
    }
}

extension BrowserBackendSessionProtocol {
    public func captureViewport(tab: BrowserBackendTab, clip: BrowserNodeBinding?, intent: BrowserCaptureIntent) async throws -> BrowserRaster {
        let raster = try await captureViewport(tab: tab, clip: clip)
        guard intent == .overview, clip == nil, max(raster.width, raster.height) > 640 else { return raster }
        guard raster.data.count <= 16 * 1024 * 1024, let source = CGImageSourceCreateWithData(raster.data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width == raster.width, height == raster.height, (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_777_216 else { throw failure(.unsupported) }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 640]
        let bytes = NSMutableData()
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let writer = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else { throw failure(.unsupported) }
        CGImageDestinationAddImage(writer, small, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(writer), bytes.length <= MCLConstants.maxInlineImageBytes,
              let jpeg = CGImageSourceCreateWithData(bytes, nil), let image = CGImageSourceCreateImageAtIndex(jpeg, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw failure(.unsupported) }
        var pixels = Data(count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { throw failure(.unsupported) }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return BrowserRaster(data: bytes as Data, mimeType: "image/jpeg", width: image.width, height: image.height, pixelSHA256: SHA256.hash(data: pixels))
    }
}
