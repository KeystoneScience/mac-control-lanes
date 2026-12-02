import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import MCLContracts
import Testing
@testable import MCLDesktopObserve

extension MCLDesktopObserveTests {
    @Test func dialogSelectionRequiresOneTypedDirectChildAndNeverReadsValues() throws {
        var rows = [0: TreeRow(children: [1, 2]), 1: TreeRow(role: "AXButton", title: "Dialog"),
                    2: TreeRow(role: "AXSheet", title: "Unrelated title")]
        let tree = FixtureTree(rows)
        #expect(try AXScanner().directDialog(tree, of: 0).root == 2)
        #expect(tree.detailReads.withLock { $0.isEmpty })
        rows[1] = TreeRow(role: "AXWindow", subrole: "AXDialog")
        #expect(throws: MCLError(code: .ambiguousTarget, message: "Multiple attached dialogs.")) { try AXScanner().directDialog(FixtureTree(rows), of: 0) }
        rows[0] = TreeRow(children: [3]); rows[3] = TreeRow(title: "Dialog", children: [2])
        #expect(throws: MCLError(code: .notApplicable, message: "No attached sheet or dialog.")) { try AXScanner().directDialog(FixtureTree(rows), of: 0) }
    }

    @Test func secureFieldsAndPasswordPanelsAreClassifiedBeforeValuesOrChildren() throws {
        let tree = FixtureTree([0: TreeRow(role: "AXWindow", children: [1, 2, 3, 5, 6]),
                                1: TreeRow(role: "AXSecureTextField", title: "secret", value: "secret"),
                                2: TreeRow(role: "AXTextField", subrole: "AXSecureTextField", value: "secret"),
                                3: TreeRow(role: "AXSheet", title: "Enter your password", children: [4]),
                                4: TreeRow(role: "AXTextField", value: "secret"),
                                5: TreeRow(role: "AXWindow", subrole: "AXPasswordPanel", children: [4]),
                                6: TreeRow(role: "AXButton", title: "OK")])
        let snapshot = tree.scan()
        #expect(tree.detailReads.withLock { $0 } == [0, 6])
        #expect(snapshot.nodes.filter(\.secure).count == 4)
        #expect(snapshot.nodes.filter(\.secure).allSatisfy { $0.label == nil && $0.value == nil && $0.actions.isEmpty })
        #expect(!String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("secret"))
    }

    @Test func pagesIn32sAndReportsEveryBudgetWithoutFalseCompletion() {
        var rows = Dictionary(uniqueKeysWithValues: (1...80).map { ($0, TreeRow()) })
        rows[0] = TreeRow(children: Array(1...80))
        let tree = FixtureTree(rows)
        let snapshot = tree.scan()
        #expect(snapshot.nodes.count == 64 && !snapshot.complete && snapshot.truncatedBy == "max_returned")
        #expect(tree.pages.withLock { $0 } == [32, 31])
        let depth = tree.scan(AXScanner(maxDepth: 0))
        #expect(!depth.complete && depth.truncatedBy == "max_depth" && depth.nodes.count == 1)
        let visits = tree.scan(AXScanner(maxVisited: 3))
        #expect(!visits.complete && visits.truncatedBy == "max_visited" && visits.nodes.count == 3)
        let late = tree.scan(expired: { true })
        #expect(!late.complete && late.truncatedBy == "deadline" && late.nodes.isEmpty)
        let exactly = FixtureTree([0: TreeRow(children: [1]), 1: TreeRow()]).scan(AXScanner(maxDepth: 1, maxVisited: 2, maxReturned: 2))
        #expect(exactly.complete && exactly.truncatedBy == nil)
        let failed = FixtureTree([0: TreeRow(children: [1])]).scan()
        #expect(!failed.complete && failed.truncatedBy == "ax_unavailable")
        let cyclic = FixtureTree([0: TreeRow(children: [1]), 1: TreeRow(children: [0])]).scan()
        #expect(cyclic.nodes.count == 2)
    }

    @Test func smallUtilitiesAreNotStageManagerShelfProof() {
        let bounds = CGRect(x: 4, y: 200, width: 100, height: 70), display = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        func shelf(_ subrole: String, _ size: CGSize, _ enabled: Bool = true, _ minimized: Bool = false, layer: Int = 0) -> Bool {
            NativeWindows.shelf(stage: enabled, layer: layer, bounds: bounds, displays: [display], subrole: subrole, logicalSize: size, minimized: minimized)
        }
        let document = CGSize(width: 900, height: 650)
        #expect(!shelf("AXFloatingWindow", document))
        #expect(!shelf("AXStandardWindow", document, layer: 3))
        #expect(!shelf("AXStandardWindow", bounds.size))
        #expect(!shelf("AXStandardWindow", document, false))
        #expect(!shelf("AXStandardWindow", document, true, true))
        #expect(shelf("AXStandardWindow", document))
    }

    @Test func cropUsesWindowLocalTopLeftCoordinatesAndHashesActualBytes() throws {
        let frame = try makeFrame(width: 240, height: 120), bounds = fixtureWindow().bounds
        for (origin, expectedRed) in [(0.0, true), (30.0, false)] {
            let roi = RectValue(x: 10, y: origin, width: 30, height: 20)
            let payload = try WindowCapturer().encode(frame, bounds: bounds, crop: roi, maxEdge: 30)
            #expect(payload.width == 30 && payload.height == 20 && payload.cropOrigin == roi && payload.scale == 1)
            let data = try #require(payload.dataBase64.flatMap { Data(base64Encoded: $0) })
            #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == payload.sha256)
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            var pixel = [UInt8](repeating: 0, count: 4)
            try pixel.withUnsafeMutableBytes { buffer in
                let bitmap = try #require(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                bitmap.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            #expect((pixel[0] > pixel[2]) == expectedRed)
        }
        for bad in [RectValue(x: -1, y: 0, width: 2, height: 2), RectValue(x: .nan, y: 0, width: 2, height: 2),
                    RectValue(x: 0, y: 0, width: .infinity, height: 2), RectValue(x: 110, y: 0, width: 11, height: 2)] {
            #expect(throws: MCLError.self) { try WindowCapturer.geometry(bounds: bounds, crop: bad, maxEdge: nil) }
        }
        #expect(try WindowCapturer.geometry(bounds: bounds, crop: nil, maxEdge: nil).edge == 640)
        #expect(try WindowCapturer.geometry(bounds: bounds, crop: nil, maxEdge: Int.max).edge == 1600)
    }

    @Test func highEntropyImageFitsTransportCeiling() throws {
        let frame = try makeFrame(width: 1600, height: 1200, noise: true)
        let png = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, frame, nil)
        #expect(CGImageDestinationFinalize(destination) && png.length > MCLConstants.maxInlineImageBytes)
        let payload = try WindowCapturer().encode(frame, bounds: RectValue(x: 0, y: 0, width: 1600, height: 1200), crop: nil, maxEdge: 9999)
        let bytes = try #require(payload.dataBase64.flatMap { Data(base64Encoded: $0) })
        #expect(bytes.count <= 512 * 1024 && payload.width < frame.width && payload.height < frame.height)
        #expect(abs(Double(payload.width) / Double(payload.height) - 4.0 / 3.0) < 0.01)
        #expect(payload.mimeType == "image/jpeg")
    }

    @Test func batchAXErrorPolicyToleratesOptionalDisplayFailuresWhileKeepingSecurityFailClosed() {
        // Real macOS NSTextView returns AXError.failure (-25200) for optional AXDescription in batch reads.
        #expect(AXQuery.shouldIgnoreBatchError(.failure, attribute: "AXDescription", verifyNulls: []))
        #expect(AXQuery.shouldIgnoreBatchError(.failure, attribute: "AXTitle", verifyNulls: []))
        // Security-critical role/subrole and verified container titles must stay strictly fail-closed.
        #expect(!AXQuery.shouldIgnoreBatchError(.failure, attribute: "AXRole", verifyNulls: []))
        #expect(!AXQuery.shouldIgnoreBatchError(.failure, attribute: "AXSubrole", verifyNulls: ["AXSubrole"]))
        #expect(!AXQuery.shouldIgnoreBatchError(.failure, attribute: "AXTitle", verifyNulls: ["AXTitle"]))
        #expect(!AXQuery.shouldIgnoreBatchError(.cannotComplete, attribute: "AXDescription", verifyNulls: []))
        #expect(!AXQuery.shouldIgnoreBatchError(.apiDisabled, attribute: "AXDescription", verifyNulls: []))
    }
}
