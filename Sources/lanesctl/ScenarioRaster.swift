import Foundation
import MCLContracts
import zlib

struct ScenarioRaster {
    let width: Int, height: Int
    let encoded: String
    let pixels: Data

    init(_ image: JSONValue) throws {
        let invalid = fixtureError("Expected a bounded RGB8 fixture PNG with unfiltered scanlines")
        guard let width = image["width"]?.fixtureInteger, let height = image["height"]?.fixtureInteger,
              (1...256).contains(width), (1...256).contains(height), let encoded = image["data"]?.stringValue,
              encoded.utf8.count <= 90_000, let data = Data(base64Encoded: encoded), data.count <= 65_536,
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { throw invalid }
        func number(_ start: Int) -> Int { data[start..<start + 4].reduce(0) { $0 << 8 | Int($1) } }
        var offset = 8, compressed = Data()
        for kind in ["IHDR", "IDAT", "IEND"] {
            guard data.count - offset >= 12 else { throw invalid }
            let size = number(offset), start = offset + 8, end = start + size
            guard size <= data.count - offset - 12, data[offset + 4..<start].elementsEqual(kind.utf8) else { throw invalid }
            let checksum = data[offset + 4..<end].withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count)) }
            guard checksum == number(end) else { throw invalid }
            switch kind {
            case "IHDR": guard size == 13, number(start) == width, number(start + 4) == height,
                               data[start + 8..<end].elementsEqual([8, 2, 0, 0, 0]) else { throw invalid }
            case "IDAT": compressed = data.subdata(in: start..<end)
            default: guard size == 0 else { throw invalid }
            }
            offset = end + 4
        }
        guard offset == data.count, !compressed.isEmpty else { throw invalid }
        let stride = width * 3 + 1, count = stride * height
        var rows = [UInt8](repeating: 0, count: count), length = UInt(count), consumed = UInt(compressed.count)
        let status = compressed.withUnsafeBytes { uncompress2(&rows, &length, $0.bindMemory(to: UInt8.self).baseAddress, &consumed) }
        guard status == Z_OK, length == count, consumed == compressed.count else { throw invalid }
        var rgb = Data(capacity: width * height * 3)
        for row in 0..<height {
            let start = row * stride; guard rows[start] == 0 else { throw invalid }; rgb.append(contentsOf: rows[start + 1..<start + stride])
        }
        self.width = width; self.height = height; self.encoded = encoded; pixels = rgb
    }
}
