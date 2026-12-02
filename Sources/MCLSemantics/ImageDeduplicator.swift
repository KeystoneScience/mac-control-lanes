import CryptoKit
import Foundation
import MCLContracts

struct ImageDeduplicator {
    private struct Scope: Hashable { let client: String; let target: String }
    private struct Entry {
        let imageID: String
        let digest: String
        let mimeType: String
        let width: Int
        let height: Int
        let scale: Double
        let crop: RectValue?
        let hasCanonicalPixels: Bool
        let touched: ContinuousClock.Instant
    }
    private var delivered: [Scope: Entry] = [:]

    mutating func check(client: String, target: String, payload: ImagePayload, pixels: Data?, force: Bool) -> ImagePayload {
        let scope = Scope(client: client, target: target)
        func result(id: String, hash: String, data: String?, same: Bool) -> ImagePayload {
            ImagePayload(imageID: id, sha256: hash, mimeType: payload.mimeType, width: payload.width, height: payload.height,
                         scale: payload.scale, cropOrigin: payload.cropOrigin, dataBase64: data, sameImage: same)
        }
        guard let encoded = payload.dataBase64, let data = Data(base64Encoded: encoded), !data.isEmpty,
              pixels?.isEmpty != true, payload.width > 0, payload.height > 0, payload.scale.isFinite, payload.scale > 0,
              payload.cropOrigin.map({ [$0.x, $0.y, $0.width, $0.height].allSatisfy(\.isFinite) }) != false else {
            delivered.removeValue(forKey: scope)
            return result(id: payload.imageID, hash: "", data: nil, same: false)
        }
        let hash = SHA256.hash(data: pixels ?? data).map { String(format: "%02x", $0) }.joined()
        let now = ContinuousClock.now
        let prior = delivered[scope]
        let same = !force && prior.map {
            $0.digest == hash && $0.mimeType == payload.mimeType && $0.width == payload.width && $0.height == payload.height &&
            $0.scale == payload.scale && $0.crop == payload.cropOrigin && $0.hasCanonicalPixels == (pixels != nil) &&
            $0.touched.duration(to: now) < .seconds(300)
        } == true
        let id = same ? prior!.imageID : payload.imageID
        if prior == nil, delivered.count >= 256, let oldest = delivered.min(by: { $0.value.touched < $1.value.touched })?.key {
            delivered.removeValue(forKey: oldest)
        }
        delivered[scope] = Entry(imageID: id, digest: hash, mimeType: payload.mimeType, width: payload.width, height: payload.height,
                                 scale: payload.scale, crop: payload.cropOrigin, hasCanonicalPixels: pixels != nil, touched: now)
        return result(id: id, hash: hash, data: same ? nil : encoded, same: same)
    }
}
