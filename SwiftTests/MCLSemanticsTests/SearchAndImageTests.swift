import Foundation
import MCLContracts
@testable import MCLSemantics
import Testing

@Suite struct SearchAndImageTests {
    @Test func findSearchesCollapsedRowsWithoutChangingViewBaseline() async throws {
        let engine = SemanticEngine(), data = snapshot(notes())
        let outline = await engine.project(snapshot: data, clientID: "A")
        let found = await engine.find(snapshot: data, query: .init(text: "PROJECT NOTE 204", role: "row", withinRef: "e2"))
        #expect(!outline.compactText.contains("204"))
        #expect(found.matches.map(\.node.ref) == ["r204"] && found.totalKnown == 1 && found.coverage == "complete")
        #expect(found.matches.first?.ancestorContext == "e2 list Notes")
        try expectO200k(found.compactText, pieces: "N|1| r|1| find| total|=|1|\n|r|204| row| \"|Project| note| |204|\"| in|=e|2| list| Notes", maximum: 23)
        let outside = await engine.find(snapshot: data, query: .init(text: "204", withinRef: "e31"))
        #expect(outside.matches.isEmpty)
        let refreshed = await engine.project(snapshot: data, clientID: "A", sinceReceipt: outline.receipt)
        #expect(refreshed.mode == "same")
    }

    @Test func groupOnlyConsecutiveSharedContextsAndKeepEachRefAndMatch() async {
        let nodes = [SemanticNode(ref: "one", role: "group", label: "Panel"),
                     .init(ref: "a", parentRef: "one", role: "button", label: "Save"),
                     .init(ref: "b", parentRef: "one", role: "button", label: "Save"),
                     .init(ref: "in=two", role: "group", label: "Panel"),
                     .init(ref: "c", parentRef: "in=two", role: "button", label: "Save"),
                     .init(ref: "in=root", role: "button", label: "Save")]
        let found = await SemanticEngine().find(snapshot: snapshot(nodes), query: .init(text: "Save"))
        #expect(found.matches.map(\.ancestorContext) == ["one group Panel", "one group Panel", "\"in=two\" group Panel", nil])
        #expect(found.compactText == """
            N1 r1 find total=4
            in=one group Panel
             a btn Save
             b btn Save
            c btn Save in="in=two" group Panel
            "in=root" btn Save
            """)
    }

    @Test func rankedTiesUseReadingOrderAndCursorIsScoped() async throws {
        let nodes = [SemanticNode(ref: "panel", role: "group", label: "Panel"),
                     .init(ref: "val", parentRef: "panel", role: "AXTextField", label: "Body", value: "cat"),
                     .init(ref: "sub", parentRef: "panel", role: "textbox", label: "Educated"),
                     .init(ref: "pre", parentRef: "panel", role: "textbox", label: "Catfish"),
                     .init(ref: "one", parentRef: "panel", role: "AXTextArea", label: "Cat"),
                     .init(ref: "two", parentRef: "panel", role: "textbox", label: "CAT"),
                     .init(ref: "btn", role: "button", label: "Cat")]
        let engine = SemanticEngine(), data = snapshot(nodes)
        let first = await engine.find(snapshot: data, query: .init(text: "cat", role: "edit", withinRef: "panel", limit: 2))
        #expect(first.matches.map(\.node.ref) == ["one", "two"] && first.totalKnown == 5)
        let cursor = try #require(first.cursor)
        let second = await engine.find(snapshot: data, query: .init(text: "cat", role: "edit", withinRef: "panel", limit: 3, cursor: cursor))
        #expect(second.matches.map(\.node.ref) == ["pre", "sub", "val"] && second.cursor == nil)
        let stale = await engine.find(snapshot: snapshot(nodes, "r2"), query: .init(text: "cat", role: "edit", withinRef: "panel", cursor: cursor))
        let wrong = await engine.find(snapshot: data, query: .init(text: "cat", role: "edit", cursor: cursor))
        for result in [stale, wrong] { #expect(result.matches.isEmpty && result.coverage == "partial" && result.totalKnown == nil) }
    }

    @Test func findDefaultsToFiveCapsAtTwentyAndDisclosesPartialCoverage() async {
        let engine = SemanticEngine(), data = snapshot(notes(), complete: false)
        let first = await engine.find(snapshot: data, query: .init(role: "AXRow"))
        #expect(first.matches.count == 5 && first.cursor != nil && first.coverage == "partial" && first.totalKnown == nil)
        let many = await engine.find(snapshot: data, query: .init(role: "listitem", limit: 100))
        #expect(many.matches.count == 20)
        let none = await engine.find(snapshot: data, query: .init(text: "outside capture"))
        #expect(none.matches.isEmpty && none.compactText.contains("partial total=?"))
    }

    private func image(_ bytes: [UInt8] = [0, 0, 0, 255], id: String = "new", width: Int = 1, height: Int = 1,
                       scale: Double = 1, mime: String = "image/png", crop: RectValue? = nil) -> ImagePayload {
        ImagePayload(imageID: id, sha256: "unverified", mimeType: mime, width: width, height: height,
                     scale: scale, cropOrigin: crop, dataBase64: Data(bytes).base64EncodedString())
    }

    @Test func imageHashUsesActualBytesAndNeverSuppressesChangedPixelsOrForce() async {
        let engine = SemanticEngine()
        let first = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: image(id: "original"))
        let same = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: image(id: "new-capture"))
        #expect(first.sha256.count == 64 && first.sha256 != "unverified" && !first.sameImage && first.dataBase64 != nil)
        #expect(same.sameImage && same.dataBase64 == nil && same.imageID == "original" && same.sha256 == first.sha256)
        let changed = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: image([1, 0, 0, 255]))
        #expect(!changed.sameImage && changed.dataBase64 != nil && changed.sha256 != same.sha256)
        let forced = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: image([1, 0, 0, 255]), force: true)
        #expect(!forced.sameImage && forced.dataBase64 != nil && forced.sha256 == changed.sha256)
    }

    @Test func roiGeometryFormatAndRecipientArePartOfImageIdentity() async {
        let engine = SemanticEngine()
        let crop = RectValue(x: 10, y: 5, width: 1, height: 1)
        for payload in [image(), image(crop: crop), image(), image(scale: 2), image(), image(width: 2), image(), image(height: 2), image(), image(mime: "image/webp")] {
            let result = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: payload)
            #expect(!result.sameImage && result.dataBase64 != nil)
        }
        let other = await engine.deduplicateImage(clientID: "B", targetHandle: "win", payload: image(mime: "image/webp"))
        let target = await engine.deduplicateImage(clientID: "A", targetHandle: "other", payload: image(mime: "image/webp"))
        #expect(!other.sameImage && !target.sameImage)
    }

    @Test func failedCaptureCannotValidateAHitAndCanonicalPixelsIgnoreEncodingNoise() async {
        let engine = SemanticEngine(), pixels = Data([1, 2, 3, 255])
        let first = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: image(), canonicalPixels: pixels)
        let recoded = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: image([1, 2]), canonicalPixels: pixels)
        #expect(!first.sameImage && recoded.sameImage)
        let different = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: image(), canonicalPixels: Data([2, 2, 3, 255]))
        #expect(!different.sameImage && different.sha256 != first.sha256)
        let missing = ImagePayload(imageID: "new", sha256: first.sha256, mimeType: "image/png", width: 1, height: 1, sameImage: true)
        let noCapture = await engine.deduplicateImage(clientID: "A", targetHandle: "win", payload: missing)
        #expect(!noCapture.sameImage && noCapture.dataBase64 == nil && noCapture.sha256.isEmpty)
    }
}
