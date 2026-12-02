import Foundation
import MCLContracts

public struct NativeMessagingFrames: Sendable {
    public static let maxBytes = 64 * 1024, maxQueued = 64
    private var buffer = Data()
    private var expected: Int?
    private var queue: [[String: JSONValue]] = []
    public private(set) var ended = false
    public init() {}

    public static func encode(_ message: [String: JSONValue]) throws -> Data {
        let body = try JSONEncoder().encode(message)
        guard body.count <= maxBytes else { throw failure(.invalidRequest) }
        var frame = Data((0..<4).map { UInt8(truncatingIfNeeded: body.count >> ($0 * 8)) })
        frame.append(body)
        return frame
    }

    public mutating func feed(_ chunk: Data) throws {
        guard !ended else { throw failure(.sessionInactive) }
        var index = chunk.startIndex
        do {
            while index < chunk.endIndex {
                let size = expected ?? 4
                let end = index + min(size - buffer.count, chunk.endIndex - index)
                buffer.append(contentsOf: chunk[index..<end]); index = end
                guard buffer.count == size else { continue }
                if expected == nil {
                    let length = buffer.enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
                    guard (1...Self.maxBytes).contains(length) else { throw failure(.invalidRequest) }
                    expected = length
                } else {
                    guard queue.count < Self.maxQueued else { throw failure(.busy) }
                    guard let message = try? JSONDecoder().decode([String: JSONValue].self, from: buffer) else { throw failure(.invalidRequest) }
                    queue.append(message); expected = nil
                }
                buffer.removeAll(keepingCapacity: true)
            }
        } catch { ended = true; queue.removeAll(); buffer.removeAll(); throw error }
    }

    public mutating func next() -> [String: JSONValue]? { queue.isEmpty ? nil : queue.removeFirst() }
    public mutating func finish() throws {
        ended = true
        guard buffer.isEmpty && expected == nil else { queue.removeAll(); throw failure(.invalidRequest) }
    }
}
