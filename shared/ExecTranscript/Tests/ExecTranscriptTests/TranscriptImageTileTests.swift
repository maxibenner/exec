#if canImport(UIKit)
import UIKit
import XCTest
@testable import ExecTranscript

@MainActor final class TranscriptImageTileTests: XCTestCase {
    private typealias Payload = (Data, String)

    private func png(_ width: Int, _ height: Int) -> Payload {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return (renderer.pngData { $0.fill(CGRect(origin: .zero, size: size)) }, "image/png")
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testTapRetriesInvalidInputThenShowsBoundedPreviewAndSavesOriginal() async throws {
        let tile = TranscriptImageTile(frame: CGRect(x: 0, y: 0, width: 210, height: 160))
        let menu = try XCTUnwrap(tile.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let invalid = png(8193, 1), valid = png(2048, 512)
        var attempts = 0, cacheReads = 0
        var saved: Payload?
        tile.configure(key: "first", label: "Sky", aspectRatio: nil, cached: { cacheReads += 1; return nil }, load: {
            attempts += 1; return attempts == 1 ? invalid : valid
        }, save: { destination, data, mime in
            XCTAssertEqual(destination, .files); saved = (data, mime)
        }, metadata: { 2 })
        try await waitUntil { tile.aspectRatio == 2 }
        XCTAssertEqual(cacheReads, 1); XCTAssertEqual(attempts, 0)
        XCTAssertEqual(tile.accessibilityLabel, "Sky")
        XCTAssertNil(tile.contextMenuInteraction(menu, configurationForMenuAtLocation: .zero))
        tile.layoutIfNeeded()
        let button = try XCTUnwrap(tile.subviews.compactMap { $0 as? UIButton }.first)
        XCTAssertEqual(button.center, CGPoint(x: 105, y: 80))
        XCTAssertTrue(button.allControlEvents.contains(.primaryActionTriggered))
        XCTAssertTrue(tile.accessibilityActivate()) // Same load path as the button, without an app host.
        XCTAssertEqual(tile.accessibilityValue, "Loading image")
        XCTAssertFalse(tile.accessibilityActivate()) // No second load while pending.
        try await waitUntil { tile.accessibilityTraits.contains(.button) }
        XCTAssertNil(tile.accessibilityCustomActions); XCTAssertNil(saved)
        XCTAssertTrue(tile.accessibilityActivate())
        try await waitUntil { tile.aspectRatio == 4 }
        XCTAssertEqual(attempts, 2)
        let raster = try XCTUnwrap(tile.subviews.compactMap { ($0 as? UIImageView)?.image?.cgImage }.first)
        XCTAssertLessThanOrEqual(raster.width, 1024)
        XCTAssertEqual(tile.accessibilityTraits, .image)
        XCTAssertNotNil(tile.contextMenuInteraction(menu, configurationForMenuAtLocation: .zero))
        let action = try XCTUnwrap(tile.accessibilityCustomActions?.first)
        XCTAssertEqual(action.name, "Save Image to Files")
        XCTAssertEqual(action.actionHandler?(action), true)
        XCTAssertEqual(saved?.0, valid.0); XCTAssertEqual(saved?.1, valid.1)
        tile.reset()
        XCTAssertEqual(action.actionHandler?(action), false)
    }

    func testOldLoadCannotReplaceReusedTileEvenWhenItIgnoresCancellation() async throws {
        let tile = TranscriptImageTile()
        var delayed: CheckedContinuation<Payload, Never>?
        var returnedCancelled = false
        tile.configure(key: "A", label: "A", aspectRatio: 1, cached: { nil }, load: {
            let payload = await withCheckedContinuation { delayed = $0 }
            returnedCancelled = Task.isCancelled
            return payload
        }, save: { _, _, _ in XCTFail() }, metadata: { nil })
        XCTAssertTrue(tile.accessibilityActivate())
        try await waitUntil { delayed != nil }
        let second = png(20, 40)
        tile.configure(key: "B", label: "B", aspectRatio: nil, cached: { second }, load: { XCTFail(); return second },
                       save: { _, _, _ in }, metadata: { XCTFail("Cache hit already supplied dimensions"); return nil })
        try await waitUntil { tile.aspectRatio == 0.5 }
        delayed?.resume(returning: png(40, 20))
        try await waitUntil { returnedCancelled }
        XCTAssertEqual(tile.aspectRatio, 0.5); XCTAssertEqual(tile.accessibilityLabel, "B")
    }

    func testMarkdownInstallsAtImagePositionsAndReflowsAfterCacheAndMetadata() async throws {
        let source = "Before ![inline](inline.png).\n\n![Cached](one.png) ![Metadata](two.png)\n\nAfter."
        let view = UIKitMarkdownView()
        let blocks = MarkdownDocument.parse(source)
        view.update(blocks, source: source, width: 250)
        let part = try XCTUnwrap(view.subviews.compactMap { $0 as? MarkdownImagePart }.first)
        let originalHeight = view.intrinsicContentSize.height
        let portrait = png(20, 40)
        var reads = 0, metadataReads = 0
        view.configureImages { tile, ref in
            tile.configure(key: ref.alt, label: ref.alt, aspectRatio: nil, cached: {
                reads += 1; return ref.alt == "Cached" ? portrait : nil
            }, load: { XCTFail("Must not fetch image bytes on mount"); return portrait }, save: { _, _, _ in }, metadata: {
                metadataReads += 1; return 0.5
            })
        }
        let tiles = part.subviews.compactMap { $0 as? TranscriptImageTile }
        XCTAssertEqual(tiles.map(\.accessibilityLabel), ["Cached", "Metadata"])
        XCTAssertEqual(view.subviews.compactMap { $0 as? MarkdownTextPart }.map { $0.text.text }, ["Before inline.", "After."])
        try await waitUntil { tiles.map(\.aspectRatio) == [0.5, 0.5] }
        XCTAssertEqual(tiles.map(\.frame.minY), [0, 0]); XCTAssertEqual(tiles.map(\.frame.width), [80, 80])
        XCTAssertEqual(originalHeight - view.intrinsicContentSize.height, MarkdownImageLayout.previewHeight + MarkdownImageLayout.spacing)
        view.update(blocks, source: source, width: 250)
        XCTAssertTrue(part.subviews.first === tiles.first)
        XCTAssertEqual(tiles.first?.accessibilityCustomActions?.first?.name, "Save Image to Files")
        XCTAssertEqual(reads, 2); XCTAssertEqual(metadataReads, 1)
        view.configureImages(nil)
        XCTAssertTrue(part.subviews.allSatisfy { $0.accessibilityIdentifier == "markdown-image-placeholder" })
        XCTAssertEqual(view.intrinsicContentSize.height, originalHeight)
        XCTAssertNil(tiles.first?.accessibilityCustomActions)
    }
}
#endif
